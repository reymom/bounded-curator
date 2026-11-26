// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AggregatorVaultHook} from "../../src/AggregatorVaultHook.sol";
import {BlockReference} from "../../src/BlockReference.sol";
import {CuratedVaultHook} from "../../src/CuratedVaultHook.sol";
import {PropAmmReference} from "../../src/PropAmmReference.sol";
import {MockMaker} from "../mocks/MockMaker.sol";
import {MockV3Pool} from "../mocks/MockV3Pool.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice The aggregator vault on a local PoolManager, over a real `PropAmmReference` and
/// `BlockReference` with mock makers behind them. Laid out like mainnet WETH/USDC, as `VaultSetup`:
/// currency0 plays USDC, currency1 plays WETH, and the reference prices currency1 in currency0.
/// The test contract is the swapper.
abstract contract AggregatorSetup is VaultSetup {
    using StateLibrary for IPoolManager;

    uint256 internal constant MAKERS = 4;
    uint16 internal constant REF_TOLERANCE_BPS = 10;
    uint8 internal constant REF_QUORUM = 3;
    uint32 internal constant VENUE_GAS = 300_000;
    uint256 internal constant LP_SHARE_BPS = 1;
    uint256 internal constant LEG_GAS = 500_000;
    // Two quotes of each of the four makers at VENUE_GAS, the 64th a call keeps back, and room.
    uint256 internal constant READ_GAS = 3_000_000;
    int24 internal constant RECENTER_HALF_WIDTH = 300;
    int24 internal constant RECENTER_MIN_DRIFT = 0;
    // How far the pool's tick may be from the reading's before a recentre is due on that alone.
    int24 internal constant RECENTER_POOL_BOUND = 100;
    // The most one recentre may move the range's centre, in basis points of price.
    uint256 internal constant MAX_RECENTER_MOVE_BPS = 500;
    // What the first swap of a block sells to each maker: 0.18 "USDC" or 0.0001 "WETH".
    uint256 internal constant DUST0 = 0.18e6;
    uint256 internal constant DUST1 = 0.0001 ether;
    // The Uniswap v3 side: the fresh path is tried from 4 bps of the swap's value over 1.3M gas at the
    // gas price, and needs more than the block reference's read floor left.
    uint256 internal constant EDGE_BPS = 4;
    uint256 internal constant PREMIUM_GAS = 1_300_000;
    uint256 internal constant SWAP_GAS_RESERVE = 3_400_000;
    uint256 internal constant MIN_NOTIONAL_UNITS = 0;
    // The mock Uniswap v3 pool pays the mid less 20%, so the fresh path beats it whatever a swap's
    // size or split unless a test sets a better price with `v3.set`.
    uint256 internal constant V3_FEE_BPS = 2_000;
    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    AggregatorVaultHook internal vault;
    PropAmmReference internal propRef;
    BlockReference internal blockRef;
    MockMaker[] internal makers;
    MockV3Pool internal v3;
    IERC20 internal token0;
    IERC20 internal token1;
    /// @dev The pool with the vault's pool's currencies, fee and tick spacing, and no hook.
    PoolKey internal hooklessKey;

    function _deployAggregator() internal {
        delete makers;
        hooklessReady = false;
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        token0 = IERC20(Currency.unwrap(currency0));
        token1 = IERC20(Currency.unwrap(currency1));
        curator = vm.addr(curatorKey);

        address[] memory list = new address[](MAKERS);
        for (uint256 i; i < MAKERS; ++i) {
            MockMaker maker = new MockMaker(manager, address(token1), address(token0), 0, 0);
            token0.transfer(address(maker), 1e30);
            token1.transfer(address(maker), 1e30);
            maker.noteBalances();
            makers.push(maker);
            list[i] = address(maker);
        }
        _setMid(MID);
        v3 = new MockV3Pool(address(token0), address(token1), MID, V3_FEE_BPS);
        token0.transfer(address(v3), 1e30);
        token1.transfer(address(v3), 1e30);
        propRef = new PropAmmReference(
            address(token1),
            address(token0),
            1 ether,
            list,
            PropAmmReference.Config(REF_TOLERANCE_BPS, REF_QUORUM, VENUE_GAS)
        );
        blockRef = new BlockReference(propRef, READ_GAS, DUST1, DUST0, manager);

        _beforeVault();
        vault = _deployAggregatorVault(_params(blockRef, currency0, currency1));
        (hook, poolKey) = (vault, vault.poolKey());
        int24 centre = _refTick(MID);
        vault.initializePool(vault.referenceSqrtPriceX96(MID), centre - HALF_WIDTH, centre + HALF_WIDTH);

        _fund(alice);
        _fund(bob);
        token0.approve(address(blockRef), type(uint256).max);
        token1.approve(address(blockRef), type(uint256).max);

        // A maker leg is paid from the PoolManager's balance before the swapper pays in. On mainnet
        // the PoolManager holds every pool's tokens; here a hookless pool gives it that depth.
        if (!hooklessReady) _initHookless(vault.referenceSqrtPriceX96(MID));
    }

    /// @dev Whether the hookless pool exists already: a vault with a v4 venue needs it before it is deployed.
    bool internal hooklessReady;

    /// @dev The hookless pool of the vault's currencies, fee and tick spacing, at `sqrtPriceX96`, with
    /// full-range liquidity.
    function _initHookless(uint160 sqrtPriceX96) internal {
        hooklessReady = true;
        hooklessKey = PoolKey(currency0, currency1, FEE, SPACING, IHooks(address(0)));
        manager.initialize(hooklessKey, sqrtPriceX96);
        modifyLiquidityRouter.modifyLiquidity(
            hooklessKey,
            ModifyLiquidityParams(TickMath.minUsableTick(SPACING), TickMath.maxUsableTick(SPACING), 1e20, bytes32(0)),
            ""
        );
    }

    /// @dev Runs after the tokens, the makers and the references exist and before the vault is deployed.
    function _beforeVault() internal virtual {}

    function _deployAggregatorVault(CuratedVaultHook.Params memory params) internal returns (AggregatorVaultHook) {
        (, bytes32 salt) = _find(FLAGS, _constructorArgs(params));
        return _create(params, salt);
    }

    /// @dev A CREATE2 salt whose address carries exactly `flags`.
    function _find(uint160 flags, bytes memory args) internal view returns (address, bytes32) {
        return HookMiner.find(address(this), flags, type(AggregatorVaultHook).creationCode, args);
    }

    function _constructorArgs(CuratedVaultHook.Params memory params) internal view virtual returns (bytes memory) {
        return abi.encode(params, RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT, _aggregation());
    }

    function _create(CuratedVaultHook.Params memory params, bytes32 salt)
        internal
        virtual
        returns (AggregatorVaultHook)
    {
        return new AggregatorVaultHook{salt: salt}(params, RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT, _aggregation());
    }

    function _aggregation() internal view virtual returns (AggregatorVaultHook.Aggregation memory) {
        return AggregatorVaultHook.Aggregation({
            lpShareBps: LP_SHARE_BPS,
            legGas: LEG_GAS,
            dust0: DUST0,
            dust1: DUST1,
            recenterPoolBound: uint256(int256(RECENTER_POOL_BOUND)),
            maxRecenterMoveBps: MAX_RECENTER_MOVE_BPS,
            v3Pool: address(v3),
            edgeBps: EDGE_BPS,
            premiumGas: PREMIUM_GAS,
            swapGasReserve: SWAP_GAS_RESERVE,
            minNotionalUnits: 0,
            ethPool: address(0),
            v4Fee: 0,
            v4TickSpacing: 0
        });
    }

    //----------//
    // Helpers  //
    //----------//

    /// @dev Every maker quotes around `mid`. Maker i's half spread is (2 + i) tenths of a basis
    /// point, so maker 0 quotes best on both sides, then 1, then 2.
    function _setMid(uint256 mid) internal {
        for (uint256 i; i < makers.length; ++i) {
            uint256 half = mid * (2 + i) / 100_000;
            makers[i].setPrices(mid - half, mid + half);
        }
    }

    /// @dev What the swapper receives of `makerOut`: the depositors' share is taken off.
    function _net(uint256 makerOut) internal pure returns (uint256) {
        return makerOut - makerOut * LP_SHARE_BPS / 10_000;
    }

    /// @dev Somebody wakes every maker and reads the reference first in this block, so the next swap
    /// sells no dust and trades on a woken reading. The sales are the test contract's, at the
    /// least amounts the block reference counts as a wake; the makers' count of swaps starts again.
    function _readFirst() internal {
        address[] memory list = new address[](MAKERS);
        for (uint256 i; i < MAKERS; ++i) {
            list[i] = address(makers[i]);
        }
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.wakeAndRead(list, true, DUST1, 1);
        assertTrue(ok && reading.woken, "woken");
        for (uint256 i; i < MAKERS; ++i) {
            makers[i].resetSwaps();
        }
    }

    /// @dev Somebody reads the reference first in this block with no wake before it.
    function _plainReadFirst() internal {
        vm.prank(makeAddr("reader"));
        blockRef.read();
    }

    /// @dev Sells exactly `amountIn` of currency0 (`zeroForOne`) or of currency1, with no price limit.
    function _swap(bool zeroForOne, uint256 amountIn) internal returns (BalanceDelta) {
        return _swap(zeroForOne, amountIn, zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
    }

    function _swap(bool zeroForOne, uint256 amountIn, uint160 sqrtPriceLimitX96) internal returns (BalanceDelta) {
        return swapRouter.swap(
            poolKey,
            SwapParams(zeroForOne, -int256(amountIn), sqrtPriceLimitX96),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }

    /// @dev What the PoolManager reverts with when `beforeSwap` reverts with `reason`.
    function _hookRevert(bytes memory reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(vault),
            IHooks.beforeSwap.selector,
            reason,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    /// @dev What the mock Uniswap v3 pool pays for `amountIn`.
    function _v3Out(bool zeroForOne, uint256 amountIn) internal view returns (uint256 out) {
        out = zeroForOne ? amountIn * 1e18 / v3.mid() : amountIn * v3.mid() / 1e18;
        out -= out * v3.feeBps() / 10_000;
    }

    /// @dev The swapper's balance change in the currency it receives.
    function _received(BalanceDelta delta, bool zeroForOne) internal pure returns (uint256) {
        return uint256(int256(zeroForOne ? delta.amount1() : delta.amount0()));
    }

    function _poolPrice() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
    }

    /// @dev Puts the pool's price at `sqrtPriceX96`, as if swaps had left it there: the price and its
    /// tick in the PoolManager's slot0, nothing else.
    function _setPoolPrice(uint160 sqrtPriceX96) internal {
        bytes32 slot = keccak256(abi.encodePacked(PoolId.unwrap(poolKey.toId()), uint256(6)));
        uint256 packed = uint256(vm.load(address(manager), slot));
        uint256 tick = uint256(uint24(TickMath.getTickAtSqrtPrice(sqrtPriceX96)));
        packed = (packed >> 184 << 184) | (tick << 160) | uint256(sqrtPriceX96);
        vm.store(address(manager), slot, bytes32(packed));
        // The active liquidity is the position's only while the price is in its range.
        int24 tick_ = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
        if (tick_ < vault.tickLower() || tick_ >= vault.tickUpper()) {
            vm.store(address(manager), bytes32(uint256(slot) + 3), bytes32(0));
        }
    }

    function _swapsOf(uint256 from, uint256 to) internal view returns (uint256 total) {
        for (uint256 i = from; i < to; ++i) {
            total += makers[i].swaps();
        }
    }
}
