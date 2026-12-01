// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {MockMaker} from "./mocks/MockMaker.sol";
import {MockV3Pool} from "./mocks/MockV3Pool.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";

/// @notice A swapper of the aggregator vault's pool, in both directions and at any gas price, while
/// the makers, the mock Uniswap v3 pool and the hookless v4 pool move, the makers stop quoting or
/// misbehave, and blocks pass. Before each swap it takes the baseline itself, at the same state: a
/// swap of the mock v3 pool and a swap of the hookless pool, each for the whole input and each
/// undone. It then compares the swap's output with the better of the two.
contract BoundHandler is Test {
    using StateLibrary for IPoolManager;

    uint256 internal constant MID = 1800e6;
    uint256 internal constant GWEI = 1e9;

    /// @dev What the handler needs of the deployment.
    struct Deployment {
        AggregatorVaultHook vault;
        BlockReference blockRef;
        IPoolManager manager;
        PoolSwapTest swapRouter;
        MockV3Pool v3;
        PoolKey hooklessKey;
        bool hasV4;
        uint256 edgeBps;
        uint256 premiumGas;
        uint256 dust0;
        uint256 dust1;
    }

    /// @dev The balances and prices a swap is measured against.
    struct Before {
        uint256 swapperIn;
        uint256 swapperOut;
        uint256 vault0;
        uint256 vault1;
        uint256 idle0;
        uint256 idle1;
        uint256 makers;
        uint256 v3Swaps;
        uint160 poolPrice;
        uint160 hooklessPrice;
    }

    /// @dev The first swap that paid less than its baseline, if any.
    struct Violation {
        bool zeroForOne;
        uint256 amountIn;
        uint256 gasPrice;
        uint256 v3Quote;
        uint256 v4Quote;
        uint256 output;
        uint256 blockNumber;
    }

    error V3Quoted(int256 amount0, int256 amount1);
    error HooklessQuoted(uint256 out);

    AggregatorVaultHook public immutable vault;
    BlockReference public immutable blockRef;
    IPoolManager public immutable manager;
    PoolSwapTest public immutable swapRouter;
    MockV3Pool public immutable v3;
    IERC20 public immutable token0;
    IERC20 public immutable token1;
    bool public immutable hasV4;
    uint256 public immutable edgeBps;
    uint256 public immutable premiumGas;
    uint256 public immutable dust0;
    uint256 public immutable dust1;
    PoolKey public key;
    PoolKey public hooklessKey;
    MockMaker[] public makers;

    // Swaps, by where they were filled.
    uint256 public swaps;
    uint256 public makerFills;
    uint256 public v3Fills;
    uint256 public v4Fills;
    uint256 public reverted;
    // Swaps the gas gate sent to the baseline without an attempt, and attempts that were undone.
    uint256 public gateShut;
    uint256 public undone;
    uint256 public swaps0For1;
    uint256 public swaps1For0;

    // What must stay at zero.
    uint256 public boundViolations;
    uint256 public notAboveViolations;
    uint256 public notEqualViolations;
    uint256 public gateViolations;
    uint256 public inputViolations;
    uint256 public strayViolations;
    uint256 public unexplained;
    uint256 public quoteFailures;
    Violation public firstViolation;

    constructor(Deployment memory d, MockMaker[] memory makers_) {
        (vault, blockRef, manager, swapRouter, v3) = (d.vault, d.blockRef, d.manager, d.swapRouter, d.v3);
        (hasV4, edgeBps, premiumGas, dust0, dust1) = (d.hasV4, d.edgeBps, d.premiumGas, d.dust0, d.dust1);
        key = d.vault.poolKey();
        hooklessKey = d.hooklessKey;
        makers = makers_;
        token0 = IERC20(Currency.unwrap(key.currency0));
        token1 = IERC20(Currency.unwrap(key.currency1));
        token0.approve(address(d.swapRouter), type(uint256).max);
        token1.approve(address(d.swapRouter), type(uint256).max);
        token0.approve(address(d.blockRef), type(uint256).max);
        token1.approve(address(d.blockRef), type(uint256).max);
    }

    //---------//
    // Swaps   //
    //---------//

    /// @dev A swap at gas price zero, where the gate always says try, at a gas price around the gate's
    /// threshold for these sizes, or at one that shuts it for most of them.
    function swap(bool zeroForOne, uint256 amountSeed, uint256 gasSeed) external {
        uint256 gasPrice;
        if (gasSeed % 3 == 1) gasPrice = bound(gasSeed >> 8, GWEI / 100, 2 * GWEI);
        else if (gasSeed % 3 == 2) gasPrice = bound(gasSeed >> 8, 2 * GWEI, 200 * GWEI);
        _swap(zeroForOne, _size(zeroForOne, amountSeed), gasPrice);
    }

    /// @dev A swap in a new block, with every maker honest and quoting within 3 bps of a common mid.
    function swapOnFreshMakers(bool zeroForOne, uint256 amountSeed, uint256 midSeed, uint256 spreadSeed) external {
        vm.roll(block.number + 1);
        _heal();
        uint256 mid = _mid(midSeed);
        for (uint256 i; i < makers.length; ++i) {
            uint256 half = mid * (uint256(keccak256(abi.encode(spreadSeed, i))) % 31) / 100_000;
            makers[i].setPrices(mid - half, mid + half);
        }
        _swap(zeroForOne, _size(zeroForOne, amountSeed), 0);
    }

    function _size(bool zeroForOne, uint256 amountSeed) internal pure returns (uint256) {
        return zeroForOne ? bound(amountSeed, 1e6, 50_000e6) : bound(amountSeed, 1e15, 30 ether);
    }

    function _swap(bool zeroForOne, uint256 amountIn, uint256 gasPrice) internal {
        vm.txGasPrice(gasPrice);
        uint256 v3Quote = _v3Quote(zeroForOne, amountIn);
        uint256 v4Quote = hasV4 ? _hooklessQuote(zeroForOne, amountIn) : 0;
        uint256 baseline = v4Quote > v3Quote ? v4Quote : v3Quote;
        Before memory b = _before(zeroForOne);

        try swapRouter.swap(key, _params(zeroForOne, amountIn), PoolSwapTest.TestSettings(false, false), "") {}
        catch {
            ++reverted;
            return;
        }
        ++swaps;
        if (zeroForOne) ++swaps0For1;
        else ++swaps1For0;

        (IERC20 tokenIn, IERC20 tokenOut) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 output = tokenOut.balanceOf(address(this)) - b.swapperOut;
        if (output < baseline) {
            if (boundViolations == 0) {
                firstViolation = Violation(zeroForOne, amountIn, gasPrice, v3Quote, v4Quote, output, block.number);
            }
            ++boundViolations;
        }
        if (b.swapperIn - tokenIn.balanceOf(address(this)) != amountIn) ++inputViolations;
        (uint256 idle0, uint256 idle1) = vault.idleBalances();
        if (
            token0.balanceOf(address(vault)) != b.vault0 || token1.balanceOf(address(vault)) != b.vault1
                || idle0 != b.idle0 || idle1 != b.idle1
        ) ++strayViolations;

        // The gate, from the handler's own baseline: the swap's value in currency1, which plays WETH.
        bool worthTrying = (zeroForOne ? baseline : amountIn) * edgeBps / 10_000 >= premiumGas * gasPrice;
        bool viaBaseline = _classify(b);
        if (!worthTrying) {
            ++gateShut;
            if (!viaBaseline) ++gateViolations;
        } else if (viaBaseline) {
            ++undone;
        }
        if (!viaBaseline && output <= baseline) ++notAboveViolations;
        if (viaBaseline && output != baseline) ++notEqualViolations;
    }

    /// @dev Where the swap was filled, from what moved: the mock v3 pool counts its swaps, the hookless
    /// pool's price moves when it trades, and a fill through the makers moves a maker's balance or the
    /// vault's pool.
    function _classify(Before memory b) internal returns (bool viaBaseline) {
        if (v3.swaps() != b.v3Swaps) {
            ++v3Fills;
            return true;
        }
        if (_price(hooklessKey) != b.hooklessPrice) {
            ++v4Fills;
            return true;
        }
        ++makerFills;
        if (_makerBalances() == b.makers && _price(key) == b.poolPrice) ++unexplained;
    }

    function _before(bool zeroForOne) internal view returns (Before memory b) {
        (IERC20 tokenIn, IERC20 tokenOut) = zeroForOne ? (token0, token1) : (token1, token0);
        b.swapperIn = tokenIn.balanceOf(address(this));
        b.swapperOut = tokenOut.balanceOf(address(this));
        b.vault0 = token0.balanceOf(address(vault));
        b.vault1 = token1.balanceOf(address(vault));
        (b.idle0, b.idle1) = vault.idleBalances();
        b.makers = _makerBalances();
        b.v3Swaps = v3.swaps();
        b.poolPrice = _price(key);
        b.hooklessPrice = _price(hooklessKey);
    }

    function _makerBalances() internal view returns (uint256 total) {
        for (uint256 i; i < makers.length; ++i) {
            total += token0.balanceOf(address(makers[i])) + token1.balanceOf(address(makers[i]));
        }
    }

    function _price(PoolKey memory k) internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(k.toId());
    }

    function _params(bool zeroForOne, uint256 amountIn) internal pure returns (SwapParams memory) {
        return SwapParams(
            zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
    }

    //---------------//
    // The baseline  //
    //---------------//

    /// @dev What the mock v3 pool pays for the whole input now: a swap of the handler's own whose
    /// callback reverts with the amounts, so nothing moves.
    function _v3Quote(bool zeroForOne, uint256 amountIn) internal returns (uint256) {
        try v3.swap(address(this), zeroForOne, int256(amountIn), _params(zeroForOne, amountIn).sqrtPriceLimitX96, "") {
            ++quoteFailures;
        } catch (bytes memory ret) {
            if (ret.length == 68 && bytes4(ret) == V3Quoted.selector) {
                int256 amount0;
                int256 amount1;
                assembly ("memory-safe") {
                    amount0 := mload(add(ret, 36))
                    amount1 := mload(add(ret, 68))
                }
                (int256 paidIn, int256 paidOut) = zeroForOne ? (amount0, amount1) : (amount1, amount0);
                if (paidIn == int256(amountIn) && paidOut <= 0) return uint256(-paidOut);
            }
            ++quoteFailures;
        }
        return 0;
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external pure {
        revert V3Quoted(amount0Delta, amount1Delta);
    }

    /// @dev What the hookless pool pays for the whole input now: a swap of the handler's own through
    /// the test router, undone by the revert that carries its output.
    function _hooklessQuote(bool zeroForOne, uint256 amountIn) internal returns (uint256 out) {
        try this.swapHooklessAndRevert(zeroForOne, amountIn) {
            ++quoteFailures;
        } catch (bytes memory ret) {
            if (ret.length == 36 && bytes4(ret) == HooklessQuoted.selector) {
                assembly ("memory-safe") {
                    out := mload(add(ret, 36))
                }
            } else {
                ++quoteFailures;
            }
        }
    }

    function swapHooklessAndRevert(bool zeroForOne, uint256 amountIn) external {
        require(msg.sender == address(this), "only the handler");
        BalanceDelta delta =
            swapRouter.swap(hooklessKey, _params(zeroForOne, amountIn), PoolSwapTest.TestSettings(false, false), "");
        (int256 paidIn, int256 paidOut) =
            zeroForOne ? (delta.amount0(), delta.amount1()) : (delta.amount1(), delta.amount0());
        revert HooklessQuoted(paidIn == -int256(amountIn) && paidOut > 0 ? uint256(paidOut) : 0);
    }

    //-------------//
    // The makers  //
    //-------------//

    function _mid(uint256 midSeed) internal pure returns (uint256) {
        return MID * (9_950 + midSeed % 101) / 10_000;
    }

    /// @dev The makers move to a mid within 0.5% of the starting one. Half the time each quotes a
    /// half spread of up to 9.5 bps; a quarter of the time one of 5 to 100 bps, worse than Uniswap;
    /// a quarter of the time each has a mid of its own within 1%, so the reference has no quorum.
    function moveMakers(uint256 midSeed, uint256 spreadSeed, uint256 kindSeed) external {
        uint256 mid = _mid(midSeed);
        uint256 kind = kindSeed % 4;
        for (uint256 i; i < makers.length; ++i) {
            uint256 r = uint256(keccak256(abi.encode(spreadSeed, i)));
            uint256 own = kind == 3 ? mid * (9_900 + (r >> 128) % 201) / 10_000 : mid;
            uint256 half = own * (kind == 2 ? 50 + r % 951 : r % 96) / 100_000;
            makers[i].setPrices(own - half, own + half);
        }
    }

    /// @dev Makers go stale or misbehave until `healMakers`. One time in three, some stop quoting any
    /// size above a dust sale: with currency1's dust as the limit the dust is sold and no reading
    /// forms after it, with currency0's the dust of currency1 is refused too. One time in three, some
    /// revert every sale, so the update a dust sale should trigger never lands. Otherwise one maker
    /// takes one of the ways a maker can misbehave towards the hook.
    function breakMakers(uint256 kindSeed, uint256 countSeed, uint256 modeSeed) external {
        uint256 kind = kindSeed % 3;
        uint256 count = 1 + countSeed % makers.length;
        if (kind == 0) {
            for (uint256 i; i < count; ++i) {
                makers[i].setSizeLimit(modeSeed % 2 == 0 ? dust1 : dust0);
            }
        } else if (kind == 1) {
            for (uint256 i; i < count; ++i) {
                makers[i].setMode(MockMaker.Mode.SwapReverts);
            }
        } else {
            MockMaker maker = makers[countSeed % makers.length];
            maker.setMode(MockMaker.Mode(modeSeed % (uint256(type(MockMaker.Mode).max) + 1)));
        }
    }

    function healMakers() external {
        _heal();
    }

    function _heal() internal {
        for (uint256 i; i < makers.length; ++i) {
            makers[i].setMode(MockMaker.Mode.Honest);
            makers[i].setSizeLimit(0);
        }
    }

    //-----------------------//
    // Uniswap and the block //
    //-----------------------//

    /// @dev The mock v3 pool moves to a mid within 0.5% of the starting one, with a fee of 0 to 30 bps
    /// or, one time in six, the 20% the set-up starts with, and sometimes a few units off its output.
    function moveV3(uint256 midSeed, uint256 feeSeed) external {
        v3.set(_mid(midSeed), feeSeed % 6 == 0 ? 2_000 : (feeSeed >> 8) % 31);
        v3.setShave((feeSeed >> 16) % 3 == 0 ? (feeSeed >> 24) % 1_000 : 0);
    }

    /// @dev Somebody trades the hookless pool, so its price leaves the makers' and the mock's.
    function moveV4(bool zeroForOne, uint256 amountSeed) external {
        uint256 amountIn = zeroForOne ? bound(amountSeed, 1e6, 3_600_000e6) : bound(amountSeed, 1e15, 2_000 ether);
        swapRouter.swap(hooklessKey, _params(zeroForOne, amountIn), PoolSwapTest.TestSettings(false, false), "");
    }

    function nextBlock() external {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 12);
    }

    /// @dev Somebody takes the block's reading before the next swap: after a wake of every maker,
    /// which the handler pays for, or by a plain read.
    function readFirst(uint256 seed) external {
        if (seed % 2 == 0) {
            address[] memory list = new address[](makers.length);
            for (uint256 i; i < list.length; ++i) {
                list[i] = address(makers[i]);
            }
            bool sellBase = (seed >> 1) % 2 == 0;
            try blockRef.wakeAndRead(list, sellBase, sellBase ? dust1 : dust0, 1) {} catch {}
        } else {
            try blockRef.read() {} catch {}
        }
    }

    function recenter() external {
        try vault.recenter() {} catch {}
    }
}

/// @notice The bound of vault 2.1 as a stateful invariant, on a local PoolManager with the mock
/// Uniswap v3 pool, the mock makers and a hookless v4 pool: every exact-input swap pays at least the
/// better Uniswap venue's output for the whole input at the state of that swap.
abstract contract AggregatorBoundInvariantBase is AggregatorSetup {
    BoundHandler internal handler;

    /// @dev Whether the vault is deployed with the hookless pool as its second baseline venue.
    function _hasV4() internal pure virtual returns (bool);

    function _beforeVault() internal override {
        if (_hasV4()) _initHookless(ReferencePrice.toSqrtPriceX96(MID, false));
    }

    function _aggregation() internal view override returns (AggregatorVaultHook.Aggregation memory a) {
        a = super._aggregation();
        if (_hasV4()) (a.v4Fee, a.v4TickSpacing) = (FEE, SPACING);
    }

    function setUp() public {
        _deployAggregator();
        _seed(alice);

        handler = new BoundHandler(
            BoundHandler.Deployment({
                vault: vault,
                blockRef: blockRef,
                manager: manager,
                swapRouter: swapRouter,
                v3: v3,
                hooklessKey: hooklessKey,
                hasV4: _hasV4(),
                edgeBps: EDGE_BPS,
                premiumGas: PREMIUM_GAS,
                dust0: DUST0,
                dust1: DUST1
            }),
            makers
        );
        token0.transfer(address(handler), 1e30);
        token1.transfer(address(handler), 1e30);

        // The handler's quote helpers and getters are not actions.
        bytes4[] memory selectors = new bytes4[](_hasV4() ? 10 : 9);
        selectors[0] = BoundHandler.swap.selector;
        selectors[1] = BoundHandler.swapOnFreshMakers.selector;
        selectors[2] = BoundHandler.moveMakers.selector;
        selectors[3] = BoundHandler.breakMakers.selector;
        selectors[4] = BoundHandler.healMakers.selector;
        selectors[5] = BoundHandler.moveV3.selector;
        selectors[6] = BoundHandler.nextBlock.selector;
        selectors[7] = BoundHandler.readFirst.selector;
        selectors[8] = BoundHandler.recenter.selector;
        if (_hasV4()) selectors[9] = BoundHandler.moveV4.selector;
        targetContract(address(handler));
        targetSelector(StdInvariant.FuzzSelector(address(handler), selectors));
    }

    /// @dev The handler's swaps reach the makers, both baseline venues and a shut gate, in both directions.
    function test_handler_reachesTheMakersAndTheBaseline() public {
        for (uint256 seed; seed < 40; ++seed) {
            handler.moveV3(seed * 7, 256 * (seed % 31) + 1);
            handler.swapOnFreshMakers(seed % 2 == 0, 1_000e6 + seed, seed * 13, seed);
            handler.swap(seed % 2 == 1, 2 ether + seed, 2 + 3 * seed);
        }
        _assertReached();
        _assertHeld();
    }

    /// @dev No swap paid less than the better of what the mock v3 pool and, when it is a venue, the
    /// hookless pool paid for the same input at the same state, and every fill through the makers
    /// paid more than that. A fill by a baseline venue paid exactly that, and a swap the gas gate
    /// turned away was filled by a baseline venue.
    function invariant_everySwapPaysAtLeastTheBaseline() public view {
        _assertHeld();
    }

    /// @dev Every swap took exactly its input from the swapper, and the vault's token balances and
    /// its idle account were after each swap what they were before it.
    function invariant_theInputIsConsumedAndTheVaultKeepsNothing() public view {
        assertEq(handler.inputViolations(), 0, "a swap took another amount than its input");
        assertEq(handler.strayViolations(), 0, "the vault's balances moved in a swap");
    }

    function _assertHeld() internal view {
        if (handler.boundViolations() != 0) {
            (
                bool zeroForOne,
                uint256 amountIn,
                uint256 gasPrice,
                uint256 v3Quote,
                uint256 v4Quote,
                uint256 output,
                uint256 blockNumber
            ) = handler.firstViolation();
            console2.log("first violation: zeroForOne, amountIn, gas price:", zeroForOne, amountIn, gasPrice);
            console2.log("v3 quote, v4 quote, output:", v3Quote, v4Quote, output);
            console2.log("block:", blockNumber);
        }
        assertEq(handler.boundViolations(), 0, "a swap paid less than the baseline");
        assertEq(handler.notAboveViolations(), 0, "a fill through the makers did not beat the baseline");
        assertEq(handler.notEqualViolations(), 0, "a baseline venue's fill was not what the handler was quoted");
        assertEq(handler.gateViolations(), 0, "a swap the gate turned away reached the makers");
        assertEq(handler.unexplained(), 0, "a swap moved neither a venue nor a maker");
        assertEq(handler.quoteFailures(), 0, "the handler's own quote failed");
    }

    function _assertReached() internal view {
        assertGt(handler.makerFills(), 0, "no swap was filled through the makers");
        assertGt(handler.v3Fills() + handler.v4Fills(), 0, "no swap was filled by a baseline venue");
        assertGt(handler.gateShut(), 0, "the gas gate turned no swap away");
        assertGt(handler.undone(), 0, "no attempt was undone");
        assertGt(handler.swaps0For1(), 0);
        assertGt(handler.swaps1For0(), 0);
    }

    /// @dev What the last run exercised, shown by `forge test -vv`.
    function afterInvariant() public view {
        console2.log("swaps, currency0 in, currency1 in:", handler.swaps(), handler.swaps0For1(), handler.swaps1For0());
        console2.log("filled through the makers:", handler.makerFills());
        console2.log("filled by the baseline, v3 and v4:", handler.v3Fills(), handler.v4Fills());
        console2.log("of the baseline fills, gate shut and attempt undone:", handler.gateShut(), handler.undone());
        console2.log("swaps that reverted:", handler.reverted());
    }
}

/// @notice The bound with both baseline venues: the mock Uniswap v3 pool and the hookless v4 pool.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 256
contract AggregatorBoundInvariantTest is AggregatorBoundInvariantBase {
    function _hasV4() internal pure override returns (bool) {
        return true;
    }
}

/// @notice The bound with Uniswap v3 as the only baseline venue.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 256
contract AggregatorBoundV3OnlyInvariantTest is AggregatorBoundInvariantBase {
    function _hasV4() internal pure override returns (bool) {
        return false;
    }
}
