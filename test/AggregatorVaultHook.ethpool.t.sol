// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";

/// @notice A Uniswap v3 pool that only answers `slot0` and the token getters: the ETH pool of a vault
/// whose pair has no WETH.
contract MockEthPool {
    address public token0;
    address public token1;
    uint160 public sqrtPriceX96;
    bool public broken;

    constructor(address token0_, address token1_, uint160 sqrtPriceX96_) {
        (token0, token1, sqrtPriceX96) = (token0_, token1_, sqrtPriceX96_);
    }

    function setBroken(bool broken_) external {
        broken = broken_;
    }

    function setPrice(uint160 sqrtPriceX96_) external {
        sqrtPriceX96 = sqrtPriceX96_;
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        require(!broken, "broken");
        return (sqrtPriceX96, 0, 0, 0, 0, 0, true);
    }
}

/// @notice The economic gate of a pair with no WETH, on a local PoolManager: the swap's value in wei is
/// the amount of one currency converted at the ETH pool's price, whichever side the pool lists it on and
/// whichever currency it is.
abstract contract AggregatorEthPoolBase is AggregatorSetup {
    uint256 constant GWEI = 1e9;
    /// @dev The wei one unit of the priced currency is worth.
    uint256 constant WEI_PER_UNIT = 1024;
    /// @dev 32 * 2^96, the price of a pool that lists the priced currency first and WETH second:
    /// 1,024 token1 per token0.
    uint160 constant SQRT_UP_Q96 = 2_535_301_200_456_458_802_993_406_410_752;
    /// @dev 2^96 / 32 = 2^91: 1/1,024 token1 per token0, the price of a pool that lists WETH first.
    uint160 constant SQRT_DOWN_Q96 = 2_475_880_078_570_760_549_798_248_448;
    address internal weth = makeAddr("a WETH");

    MockEthPool internal ethPool;

    function setUp() public {
        _deployAggregator();
        _seed(alice);
    }

    /// @dev Whether the priced currency is currency0, as the vault's constructor will find.
    function _pricedIs0() internal pure virtual returns (bool);

    /// @dev The pool exists before the vault's salt is mined, with the setup's tokens.
    function _beforeVault() internal override {
        address priced = address(_pricedIs0() ? token0 : token1);
        // The priced currency listed first (WETH second) at 1,024 wei per unit, or WETH listed first at 1/1,024.
        ethPool =
            _pricedIs0() ? new MockEthPool(priced, weth, SQRT_UP_Q96) : new MockEthPool(weth, priced, SQRT_DOWN_Q96);
    }

    function _aggregation() internal view override returns (AggregatorVaultHook.Aggregation memory a) {
        a = super._aggregation();
        a.ethPool = address(ethPool);
    }

    /// @dev The wei threshold at 1 gwei: `notional * edgeBps / 10_000 >= premiumGas * gasprice`.
    function _thresholdWei() internal pure returns (uint256) {
        return PREMIUM_GAS * GWEI * 10_000 / EDGE_BPS;
    }

    /// @dev What `_swap` of the currency that is not priced needs as input for its v3 quote to be worth
    /// `weiValue`: the quote of the priced currency, which the mock v3 pool pays at its mid less the fee.
    function _unpricedInputWorth(bool unpricedIs0, uint256 weiValue) internal view returns (uint256) {
        uint256 pricedUnits = weiValue / WEI_PER_UNIT;
        // The priced currency out of the mock v3 pool, for `x` of the other: x * mid (or / mid) * (1 - fee).
        uint256 grossOut = pricedUnits * 10_000 / (10_000 - V3_FEE_BPS);
        // Currency0 in pays currency1 at 1e18 / mid per unit; currency1 in pays currency0 at mid / 1e18.
        return unpricedIs0 ? grossOut * v3.mid() / 1e18 : grossOut * 1e18 / v3.mid();
    }

    //-----------------------------//
    // Constructor                 //
    //-----------------------------//

    /// @dev The ETH pool must hold exactly one of the vault's currencies.
    function test_constructor_theEthPoolMustHoldExactlyOneOfTheCurrencies() public {
        MockEthPool both = new MockEthPool(address(token0), address(token1), SQRT_UP_Q96);
        MockEthPool neither = new MockEthPool(weth, makeAddr("another token"), SQRT_UP_Q96);
        _refusedWith(address(both));
        _refusedWith(address(neither));
    }

    function _refusedWith(address pool) internal {
        AggregatorVaultHook.Aggregation memory a = super._aggregation();
        a.ethPool = pool;
        CuratedVaultHook.Params memory params = _params(blockRef, currency0, currency1);
        vm.pauseGasMetering();
        (, bytes32 salt) = _find(FLAGS, abi.encode(params, RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT, a));
        vm.resumeGasMetering();
        vm.expectRevert(AggregatorVaultHook.InvalidAggregation.selector);
        new AggregatorVaultHook{salt: salt}(params, RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT, a);
    }

    //-----------------------------//
    // The gate                    //
    //-----------------------------//

    /// @dev Selling the priced currency, its amount times its price in wei is the value: the fresh path is
    /// tried at the threshold and not one unit below it.
    function test_gate_theThresholdIsInWeiOfThePricedCurrency() public {
        vm.txGasPrice(GWEI);
        bool zeroForOne = _pricedIs0();
        uint256 units = _thresholdWei() / WEI_PER_UNIT;

        _readFirst();
        _swap(zeroForOne, units - 1);
        assertEq(_swapsOf(0, MAKERS), 0, "just below: not tried");
        vm.roll(block.number + 1);
        _readFirst();
        _swap(zeroForOne, units);
        assertEq(_swapsOf(0, MAKERS), 1, "at the threshold: tried");
    }

    /// @dev Selling the other currency, the value is Uniswap v3's output of the priced currency, converted.
    function test_gate_theOtherCurrencyIsValuedAtWhatUniswapV3PaysForIt() public {
        vm.txGasPrice(GWEI);
        bool zeroForOne = !_pricedIs0();
        uint256 worth = _unpricedInputWorth(zeroForOne, _thresholdWei());

        _readFirst();
        _swap(zeroForOne, worth * 95 / 100);
        assertEq(_swapsOf(0, MAKERS), 0, "5% below: not tried");
        vm.roll(block.number + 1);
        _readFirst();
        _swap(zeroForOne, worth * 105 / 100);
        assertEq(_swapsOf(0, MAKERS), 1, "5% above: tried");
    }

    /// @dev A pool with no price, or one that reverts, shuts the gate and the swap goes to Uniswap v3: it
    /// does not revert.
    function test_gate_anEthPoolThatDoesNotAnswerShutsTheGateAndV3Fills() public {
        vm.txGasPrice(GWEI);
        bool zeroForOne = _pricedIs0();
        uint256 units = _thresholdWei() / WEI_PER_UNIT * 11 / 10;

        ethPool.setPrice(0);
        _readFirst();
        _swap(zeroForOne, units);
        assertEq(_swapsOf(0, MAKERS), 0, "no price: not tried");

        ethPool.setPrice(zeroForOne ? SQRT_UP_Q96 : SQRT_DOWN_Q96);
        ethPool.setBroken(true);
        vm.roll(block.number + 1);
        _readFirst();
        uint256 out = _received(_swap(zeroForOne, units), zeroForOne);
        assertEq(_swapsOf(0, MAKERS), 0, "reverting pool: not tried");
        assertEq(out, _v3Out(zeroForOne, units), "Uniswap v3 filled the whole input");
    }
}

/// @notice The priced currency is currency0.
contract AggregatorEthPoolCurrency0Test is AggregatorEthPoolBase {
    function _pricedIs0() internal pure override returns (bool) {
        return true;
    }
}

/// @notice The priced currency is currency1, and the pool lists WETH first.
contract AggregatorEthPoolCurrency1Test is AggregatorEthPoolBase {
    function _pricedIs0() internal pure override returns (bool) {
        return false;
    }
}
