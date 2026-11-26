// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {RecenteringVaultHook} from "../src/RecenteringVaultHook.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";

interface IUniswapV3Slot0 {
    function slot0() external view returns (uint160 sqrtPriceX96, int24, uint16, uint16, uint16, uint8, bool);
}

/// @notice The token getters, fee and factory of a Uniswap v3 pool.
interface IUniswapV3PoolInfo {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
    function factory() external view returns (address);
}

/// @notice The reads of the Uniswap v4 StateView lens.
interface IStateView {
    function getLiquidity(bytes32 poolId) external view returns (uint128 liquidity);
}

/// @notice The pool lookup of the Uniswap v3 factory.
interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

/// @notice Deploys the price reference, the vault hook at a mined address, and its pool. The default
/// pair is USDC/WETH; `PAIR` selects another. See script/README.md.
/// @dev `run` refuses any chain but 31337 unless `DEPLOY_MAINNET=true` is set. Every parameter has a
/// default and an environment override. `RECENTER=true` deploys the recentering vault instead.
/// `runAggregator` deploys the aggregator vault over a reference that is already deployed.
///
/// The aggregator vault is deployed for one pair at a time: `PAIR` is `USDC_WETH` (default), `WETH_USDT`,
/// `USDC_WBTC`, `USDC_CBBTC` or `CUSTOM`. A preset is `pair()`'s table; any of these environment values
/// replaces its field, and `CUSTOM` starts from nothing: `BASE`, `QUOTE`, `MAKERS` (comma-separated),
/// `V3_POOL`, `V4_FEE` and `V4_TICK_SPACING` (the hookless Uniswap v4 pool of the two tokens that is a
/// second baseline venue; a tick spacing of zero is none), `ETH_POOL` (zero when the base token is WETH), `DUST_BASE` and `DUST_QUOTE` (what the first
/// swap of a block sells to each maker, in the token's own units), `REFERENCE_BASE_AMOUNT` and
/// `REFERENCE_VENUE_GAS`. `AGG_TOLERANCE_BPS` (default 20) and `AGG_QUORUM` (default 3) apply to the
/// reference of any pair. The swap library is the same bytecode for every pair: see `script/README.md`
/// for deploying a second pair over a library that is already on chain.
contract Deploy is Script {
    /// @dev The deterministic deployment proxy `forge script` and anvil both use for CREATE2.
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address public constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    /// @dev The Uniswap v4 StateView lens, which the hookless v4 pool of a pair is checked against.
    address public constant STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    /// @dev The Uniswap v3 factory, which every v3 pool the script names is checked against.
    address public constant UNISWAP_V3_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    /// @dev Uniswap v3 USDC/WETH 0.05%: the same token order as the new pool, so its sqrt price
    /// is a starting price for it.
    address public constant UNISWAP_V3_USDC_WETH_005 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    /// @dev Uniswap v3 WETH/USDT 0.05%, which pays the most for swaps of $1,000 to $10,000; the 0.3% pool pays more
    /// from about $100,000.
    address public constant UNISWAP_V3_WETH_USDT_005 = 0x11b815efB8f581194ae79006d24E0d814B7697F6;
    /// @dev Uniswap v3 WBTC/USDC 0.3%: the pool with the most liquidity of the pair, and the best price at both sizes.
    address public constant UNISWAP_V3_WBTC_USDC_03 = 0x99ac8cA7087fA4A2A1FB6357269965A2014ABc35;
    /// @dev Uniswap v3 cbBTC/USDC 0.3%: the only tier of the pair with liquidity at the market price.
    address public constant UNISWAP_V3_CBBTC_USDC_03 = 0x4548280AC92507C9092a511C7396Cbea78FA9E49;

    /// @notice What one pair's deployment is made of.
    /// @param base The reference's base token: the one whose amount the makers are asked to price.
    /// @param quote The reference's quote token.
    /// @param makers The reference's venues, at the address each answers `quote` and `swap` at.
    /// @param v3Pool The Uniswap v3 pool every swap is priced against and falls back to.
    /// @param ethPool The Uniswap v3 pool that prices one of the two tokens in WETH, zero when the base is WETH.
    /// @param v4Fee The fee of the hookless Uniswap v4 pool of the two tokens that is the second baseline venue.
    /// @param v4TickSpacing Its tick spacing, zero for no second venue.
    /// @param dustBase What the first swap of a block sells to each maker when it sells the base token.
    /// @param dustQuote The same for the quote token.
    /// @param baseAmount The base-token amount every maker is asked to price for the reference.
    /// @param venueGas Gas given to each quote the reference asks a maker.
    struct Pair {
        address base;
        address quote;
        address[] makers;
        address v3Pool;
        address ethPool;
        uint24 v4Fee;
        int24 v4TickSpacing;
        uint256 dustBase;
        uint256 dustQuote;
        uint256 baseAmount;
        uint32 venueGas;
    }

    /// @notice Which vault `deployVariant` deploys.
    /// @param recenter False: the base `CuratedVaultHook`, reading the reference. True: a
    /// `RecenteringVaultHook`, reading it through a `BlockReference`.
    /// @param halfWidth The recentering vault's `recenterHalfWidth`, in ticks.
    /// @param minDrift Its `recenterMinDrift`, in ticks.
    struct Variant {
        bool recenter;
        int24 halfWidth;
        int24 minDrift;
    }

    /// @dev The reference the live vault reads, deployed 19 Nov 2026: nine venues, quorum three.
    address public constant LIVE_REFERENCE = 0x034e11d2edE32c789AD6BB6Bc325700f67AfD3cb;

    error LocalChainOnly(uint256 chainId);
    error Create2Failed();
    error BlockReferenceMismatch();
    error UnknownPair(string name);
    /// @notice The hookless Uniswap v4 pool named for the pair has no liquidity in range.
    error V4PoolEmpty(bytes32 poolId);
    /// @notice A pool of the pair is not the Uniswap v3 factory's pool of its two tokens and fee.
    error NotAFactoryPool(address pool);
    /// @notice The v3 pool is not a pool of the pair's two tokens.
    error PoolNotOfThePair(address pool);

    function run() external returns (PropAmmReference priceReference, CuratedVaultHook hook) {
        if (block.chainid != 31337 && !vm.envOr("DEPLOY_MAINNET", false)) revert LocalChainOnly(block.chainid);
        address deployer = msg.sender;
        vm.startBroadcast(deployer);
        (priceReference, hook) = deploy(deployer);
        vm.stopBroadcast();
    }

    /// @notice Deploys the aggregator vault over `REFERENCE` (default: the live vault's reference):
    /// `forge script script/Deploy.s.sol --sig "runAggregator()"`. The same guard as `run`.
    function runAggregator() external returns (BlockReference blockReference, AggregatorVaultHook hook) {
        if (block.chainid != 31337 && !vm.envOr("DEPLOY_MAINNET", false)) revert LocalChainOnly(block.chainid);
        address deployer = msg.sender;
        vm.startBroadcast(deployer);
        address given = vm.envOr("REFERENCE", address(0));
        PropAmmReference priceReference = given == address(0) ? deployAggregatorReference() : PropAmmReference(given);
        (blockReference, hook) = deployAggregator(deployer, priceReference);
        vm.stopBroadcast();
    }

    /// @notice The pair `PAIR` names, with the environment's overrides, checked against the chain: the
    /// two tokens differ, and each v3 pool is the factory's pool of its own two tokens and fee.
    /// @dev The makers of a preset are those that answered `quote` both ways at the reference's size
    /// and took a dust sale from the PoolManager as recipient in the fork tests, at the address each
    /// answers at (Metric at the router's METRIC venue, Kipseli at its pricing contract). The deepest v3
    /// tier is the one that pays most for $1,000 to $10,000 swaps.
    function pair() public view returns (Pair memory p) {
        string memory name = _pairName();
        bytes32 id = keccak256(bytes(name));
        if (id == keccak256("USDC_WETH")) {
            // The aggregator's own reference: the five makers whose dust sale fills in the blocks Titan
            // builds (Goliath, Bebop, El Zorro, Kipseli, Tempest). With all of a reference's venues
            // needed for a woken reading, fewer and steadier makers wake it.
            p.makers = new address[](5);
            p.makers[0] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
            p.makers[1] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a; // Bebop
            p.makers[2] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3; // El Zorro
            p.makers[3] = 0x71e790dd841c8A9061487cb3E78C288E75cE0B3d; // Kipseli
            p.makers[4] = 0x00000003f1ec2379e79F58E12EC6C4F51Ee92149; // Tempest
            (p.base, p.quote, p.v3Pool) = (WETH, USDC, UNISWAP_V3_USDC_WETH_005);
            p.dustBase = vm.envOr("DUST_WETH", uint256(0.00005 ether));
            p.dustQuote = vm.envOr("DUST_USDC", uint256(0.1e6));
            p.baseAmount = 1 ether;
            p.venueGas = 350_000;
        } else if (id == keccak256("WETH_USDT")) {
            // Five of the seven makers that answer WETH/USDT both ways at 1 WETH: the cheapest to quote.
            p.makers = new address[](5);
            p.makers[0] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
            p.makers[1] = 0x00000003f1ec2379e79F58E12EC6C4F51Ee92149; // Tempest
            p.makers[2] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE; // Stelaxis
            p.makers[3] = 0xc72F21E158B62658fdCb745D786A43A205030f3c; // Jolt
            p.makers[4] = 0xF6d5b2FefeC7B420d9990b95790ADFD3D4c4F977; // Fermi
            (p.base, p.quote, p.v3Pool) = (WETH, USDT, UNISWAP_V3_WETH_USDT_005);
            p.dustBase = 0.00005 ether;
            p.dustQuote = 0.1e6;
            p.baseAmount = 1 ether;
            p.venueGas = 350_000;
        } else if (id == keccak256("USDC_WBTC")) {
            // The three makers that answer WBTC into USDC at 0.025 WBTC and are cheap to quote (57k to 149k
            // gas a quote). Metric answers too, at 492k gas, which no reference of 350k gas per quote reads.
            p.makers = new address[](3);
            p.makers[0] = 0xc72F21E158B62658fdCb745D786A43A205030f3c; // Jolt
            p.makers[1] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE; // Stelaxis
            p.makers[2] = 0x71e790dd841c8A9061487cb3E78C288E75cE0B3d; // Kipseli
            (p.base, p.quote, p.v3Pool, p.ethPool) = (WBTC, USDC, UNISWAP_V3_WBTC_USDC_03, UNISWAP_V3_USDC_WETH_005);
            // The hookless v4 pool at 0.3%: quotes within 30 bps of the v3 one at $1,000 to $10,000, usually
            // below it (26 Nov: in-range liquidity 1.9e11), so the v3 pool often keeps the swap and the v4 pool
            // is there for the blocks where it pays more.
            (p.v4Fee, p.v4TickSpacing) = (3000, 60);
            p.dustBase = 300;
            p.dustQuote = 0.1e6;
            p.baseAmount = 0.025e8;
            p.venueGas = 350_000;
        } else if (id == keccak256("USDC_CBBTC")) {
            // The three makers that answer cbBTC into USDC both ways: all three are needed for a reading.
            p.makers = new address[](3);
            p.makers[0] = 0xF6d5b2FefeC7B420d9990b95790ADFD3D4c4F977; // Fermi
            p.makers[1] = 0x71e790dd841c8A9061487cb3E78C288E75cE0B3d; // Kipseli
            p.makers[2] = 0x99Ab7c1C5eab47801F7937075998527a550fbA8a; // Metric
            (p.base, p.quote, p.v3Pool, p.ethPool) = (CBBTC, USDC, UNISWAP_V3_CBBTC_USDC_03, UNISWAP_V3_USDC_WETH_005);
            // Where the pair's depth is: the hookless v4 pool at 0.3% pays about 5% more than the v3 0.3% pool
            // for $10,000 and more than twice as much for 1 cbBTC (26 Nov).
            (p.v4Fee, p.v4TickSpacing) = (3000, 60);
            p.dustBase = 300;
            p.dustQuote = 0.1e6;
            p.baseAmount = 0.025e8;
            p.venueGas = 350_000;
        } else if (id != keccak256("CUSTOM")) {
            revert UnknownPair(name);
        }

        p.base = vm.envOr("BASE", p.base);
        p.quote = vm.envOr("QUOTE", p.quote);
        p.makers = vm.envOr("MAKERS", ",", p.makers);
        p.v3Pool = vm.envOr("V3_POOL", p.v3Pool);
        p.ethPool = vm.envOr("ETH_POOL", p.ethPool);
        p.v4Fee = uint24(_envUint("V4_FEE", p.v4Fee));
        p.v4TickSpacing = int24(int256(_envUint("V4_TICK_SPACING", uint256(int256(p.v4TickSpacing)))));
        p.dustBase = vm.envOr("DUST_BASE", p.dustBase);
        p.dustQuote = vm.envOr("DUST_QUOTE", p.dustQuote);
        p.baseAmount = vm.envOr("REFERENCE_BASE_AMOUNT", p.baseAmount);
        p.venueGas = uint32(vm.envOr("REFERENCE_VENUE_GAS", uint256(p.venueGas)));
        _checkPair(p);
    }

    /// @dev The name of the pair to deploy; virtual so that a test can choose one without the process-wide
    /// environment, which parallel tests share.
    function _pairName() internal view virtual returns (string memory) {
        return vm.envOr("PAIR", string("USDC_WETH"));
    }

    /// @dev Both pools are the factory's, and the v3 pool is of the pair's two tokens.
    function _checkPair(Pair memory p) internal view {
        if (p.base == address(0) || p.quote == address(0) || p.base == p.quote) revert PoolNotOfThePair(p.v3Pool);
        _checkFactoryPool(p.v3Pool);
        address token0 = IUniswapV3PoolInfo(p.v3Pool).token0();
        address token1 = IUniswapV3PoolInfo(p.v3Pool).token1();
        if (!((token0 == p.base && token1 == p.quote) || (token0 == p.quote && token1 == p.base))) {
            revert PoolNotOfThePair(p.v3Pool);
        }
        if (p.ethPool != address(0)) _checkFactoryPool(p.ethPool);
        if (p.v4TickSpacing != 0) {
            (address low, address high) = p.base < p.quote ? (p.base, p.quote) : (p.quote, p.base);
            bytes32 id = keccak256(abi.encode(low, high, p.v4Fee, p.v4TickSpacing, address(0)));
            if (IStateView(STATE_VIEW).getLiquidity(id) == 0) revert V4PoolEmpty(id);
        }
    }

    function _checkFactoryPool(address pool) internal view {
        IUniswapV3PoolInfo info = IUniswapV3PoolInfo(pool);
        if (
            info.factory() != UNISWAP_V3_FACTORY
                || IUniswapV3Factory(UNISWAP_V3_FACTORY).getPool(info.token0(), info.token1(), info.fee()) != pool
        ) revert NotAFactoryPool(pool);
    }

    /// @notice The aggregator's own reference, for the pair `PAIR` names (default USDC/WETH): its makers,
    /// quorum `AGG_QUORUM` (default 3), outliers beyond `AGG_TOLERANCE_BPS` (default 20) dropped, the
    /// pair's base amount and venue gas. `runAggregator` deploys it unless `REFERENCE` names one; the live
    /// vault keeps `LIVE_REFERENCE`.
    function deployAggregatorReference() public returns (PropAmmReference) {
        Pair memory p = pair();
        return new PropAmmReference(
            p.base,
            p.quote,
            p.baseAmount,
            p.makers,
            PropAmmReference.Config(
                uint16(vm.envOr("AGG_TOLERANCE_BPS", uint256(20))),
                uint8(vm.envOr("AGG_QUORUM", uint256(3))),
                p.venueGas
            )
        );
    }

    /// @notice The aggregator deployment: a block reference over `priceReference` (`BLOCK_REFERENCE`
    /// reuses one), the swap library, which `forge` deploys and links unless `--libraries` gives it an
    /// address, the aggregator vault at an address mined for its four permissions, and its pool of
    /// the pair `PAIR` names (default USDC/WETH).
    /// @dev The pool starts at the reference's reading of this block when there is one, which
    /// needs the makers' quotes of the block; otherwise at Uniswap v3's price, unless
    /// `INIT_SQRT_PRICE_X96` gives one. The first recentre moves it to the reference either way.
    /// The swap path's values: `LP_SHARE_BPS` (default 1), `LEG_GAS` (500,000), and the pair's dust,
    /// which the first swap of a block sells to each maker (`DUST_USDC` and `DUST_WETH` of the default
    /// pair, `DUST_BASE` and `DUST_QUOTE` of any),
    /// and `RECENTER_POOL_BOUND` (default the recentre's drift): the ticks between the pool's price
    /// and the reading beyond which a recentre is due on that alone, and `MAX_RECENTER_MOVE_BPS`
    /// (default 500): the most one recentre may move the range's centre, in basis points of price.
    /// The baseline: the pair's Uniswap v3 pool and, when the pair has one, its hookless Uniswap v4 pool (`pair()`).
    /// The Uniswap v3 side: `EDGE_BPS` (default 4) and
    /// `PREMIUM_GAS` (default 1,300,000) set the swap size from which the fresh path is tried at a
    /// gas price, `MIN_NOTIONAL_FINNEY` (default 1,000: 1 ETH of the swap's value, zero for none) the size
    /// below which it is never tried, and `SWAP_GAS_RESERVE` is the gas that must be left when it is: by default the
    /// block reference's read floor plus 2,050,000, which is 765,000 over what a fill with the
    /// aggregator's five makers needed beyond the floor, measured on a fork.
    function deployAggregator(address deployer, PropAmmReference priceReference)
        public
        returns (BlockReference blockReference, AggregatorVaultHook hook)
    {
        Pair memory p = pair();
        blockReference = _blockReference(priceReference, p.dustBase, p.dustQuote);
        CuratedVaultHook.Params memory params = _params(deployer, blockReference, p.base, p.quote);
        int24 halfWidth = int24(int256(vm.envOr("INIT_HALF_WIDTH", uint256(600))));
        hook = _deployAggregator(params, halfWidth, p);

        uint160 sqrtPriceX96 = uint160(vm.envOr("INIT_SQRT_PRICE_X96", uint256(0)));
        bool atReference;
        if (sqrtPriceX96 == 0) {
            BlockReference.BlockReading memory reading;
            (atReference, reading) = _readInSimulation(blockReference);
            sqrtPriceX96 = reading.sqrtPriceX96;
        }
        if (sqrtPriceX96 == 0) (sqrtPriceX96,,,,,,) = IUniswapV3Slot0(p.v3Pool).slot0();
        int24 centre = TickMath.getTickAtSqrtPrice(sqrtPriceX96) / params.tickSpacing * params.tickSpacing;
        hook.initializePool(sqrtPriceX96, centre - halfWidth, centre + halfWidth);
        uint256 shareCap = vm.envOr("SHARE_CAP", uint256(0));
        if (shareCap != 0) hook.setShareCap(shareCap);

        console2.log("PropAmmReference:", address(priceReference));
        console2.log("BlockReference:", address(blockReference));
        console2.log("AggregatorVaultHook:", address(hook));
        console2.log("pool id:");
        console2.logBytes32(PoolId.unwrap(hook.poolId()));
        console2.log("pool initialised at the reference's reading of this block:", atReference);
        console2.log("initial tick, range:");
        console2.logInt(centre);
        console2.logInt(centre - halfWidth);
        console2.logInt(centre + halfWidth);
    }

    /// @dev A read that may store needs `minReadGas` left, which is more than the gas a broadcast
    /// transaction takes from its simulation, where the makers are stale and the read ends early:
    /// sent, it reverts `ReadGasTooLow` and stops the script after the contracts are deployed. So
    /// the read is made in the simulation only, outside the broadcast, and costs nothing.
    function _readInSimulation(BlockReference blockReference)
        internal
        returns (bool ok, BlockReference.BlockReading memory reading)
    {
        bool broadcasting = true;
        try vm.stopBroadcast() {}
        catch {
            broadcasting = false;
        }
        (ok, reading) = blockReference.read();
        if (broadcasting) vm.startBroadcast(msg.sender);
    }

    /// @dev An environment value of the aggregator's deployment, or `fallback_`. A function so that a
    /// test can set these without the process-wide environment, which parallel tests share.
    function _envUint(string memory name, uint256 fallback_) internal view virtual returns (uint256) {
        return vm.envOr(name, fallback_);
    }

    /// @dev An address of the environment, or `fallback_`; virtual for the same reason as `_envUint`.
    function _envAddress(string memory name, address fallback_) internal view virtual returns (address) {
        return vm.envOr(name, fallback_);
    }

    /// @dev The swap path's values for `p`. The dust of currency0 is the dust of whichever of the pair's
    /// tokens is currency0.
    function _aggregation(CuratedVaultHook.Params memory params, Pair memory p, uint256 minDrift, uint256 minReadGas)
        internal
        view
        returns (AggregatorVaultHook.Aggregation memory)
    {
        bool baseIs0 = Currency.unwrap(params.currency0) == p.base;
        return AggregatorVaultHook.Aggregation({
            lpShareBps: vm.envOr("LP_SHARE_BPS", uint256(1)),
            legGas: vm.envOr("LEG_GAS", uint256(500_000)),
            dust0: baseIs0 ? p.dustBase : p.dustQuote,
            dust1: baseIs0 ? p.dustQuote : p.dustBase,
            recenterPoolBound: _envUint("RECENTER_POOL_BOUND", minDrift),
            maxRecenterMoveBps: vm.envOr("MAX_RECENTER_MOVE_BPS", uint256(500)),
            v3Pool: p.v3Pool,
            edgeBps: vm.envOr("EDGE_BPS", uint256(4)),
            premiumGas: vm.envOr("PREMIUM_GAS", uint256(1_300_000)),
            swapGasReserve: _envUint("SWAP_GAS_RESERVE", minReadGas + 2_050_000),
            minNotionalUnits: _envUint("MIN_NOTIONAL_FINNEY", 1_000),
            ethPool: p.ethPool,
            v4Fee: p.v4Fee,
            v4TickSpacing: p.v4TickSpacing
        });
    }

    /// @dev The aggregator vault's address carries the vault's two permissions, `beforeSwap` and
    /// its return delta. It recentres on ranges of `RECENTER_HALF_WIDTH` (default `halfWidth`)
    /// once the reference has moved `RECENTER_MIN_DRIFT` (default half of it).
    function _deployAggregator(CuratedVaultHook.Params memory params, int24 halfWidth, Pair memory p)
        internal
        returns (AggregatorVaultHook hook)
    {
        uint256 minReadGas = BlockReference(address(params.priceReference)).minReadGas();
        int24 recenterHalfWidth = int24(int256(_envUint("RECENTER_HALF_WIDTH", uint256(int256(halfWidth)))));
        uint256 minDrift = _envUint("RECENTER_MIN_DRIFT", uint256(int256(recenterHalfWidth / 2)));
        bytes memory constructorArgs = abi.encode(
            params, recenterHalfWidth, int24(int256(minDrift)), _aggregation(params, p, minDrift, minReadGas)
        );
        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
                | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
        );
        bytes memory creationCode = type(AggregatorVaultHook).creationCode;
        (address expected, bytes32 salt) = HookMiner.find(CREATE2_DEPLOYER, flags, creationCode, constructorArgs);

        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, creationCode, constructorArgs));
        if (!ok || expected.code.length == 0) revert Create2Failed();
        hook = AggregatorVaultHook(expected);
    }

    /// @notice The deployment itself, with `deployer` as owner of the hook. The reference has no owner;
    /// `REFERENCE` reuses one already deployed instead of deploying another. `SHARE_CAP` caps the shares.
    /// `RECENTER=true` deploys the recentering vault, with `RECENTER_HALF_WIDTH` (default
    /// `INIT_HALF_WIDTH`) and `RECENTER_MIN_DRIFT` (default half of it); `BLOCK_REFERENCE` reuses a
    /// block reference of the same reference.
    /// @dev The caller of the contracts must be `deployer`: the broadcaster in `run`, this contract in a test.
    function deploy(address deployer) public returns (PropAmmReference priceReference, CuratedVaultHook hook) {
        int24 halfWidth = int24(int256(vm.envOr("RECENTER_HALF_WIDTH", vm.envOr("INIT_HALF_WIDTH", uint256(600)))));
        Variant memory variant = Variant({
            recenter: vm.envOr("RECENTER", false),
            halfWidth: halfWidth,
            minDrift: int24(int256(vm.envOr("RECENTER_MIN_DRIFT", uint256(int256(halfWidth / 2)))))
        });
        return deployVariant(deployer, variant);
    }

    /// @notice `deploy`, with the vault chosen by `variant` rather than by the environment.
    function deployVariant(address deployer, Variant memory variant)
        public
        returns (PropAmmReference priceReference, CuratedVaultHook hook)
    {
        priceReference = PropAmmReference(vm.envOr("REFERENCE", address(0)));
        if (address(priceReference) == address(0)) {
            priceReference = new PropAmmReference(
                WETH,
                USDC,
                vm.envOr("REFERENCE_BASE_AMOUNT", uint256(1 ether)),
                _venues(),
                PropAmmReference.Config({
                    maxDeviationBps: uint16(vm.envOr("REFERENCE_MAX_DEVIATION_BPS", uint256(50))),
                    minVenues: uint8(vm.envOr("REFERENCE_MIN_VENUES", uint256(3))),
                    venueGasLimit: uint32(vm.envOr("REFERENCE_VENUE_GAS", uint256(350_000)))
                })
            );
        }

        IPriceReference hookReference = priceReference;
        if (variant.recenter) hookReference = _blockReference(priceReference);
        CuratedVaultHook.Params memory params = _params(deployer, hookReference);
        hook = variant.recenter ? _deployRecentering(params, variant) : _deployHook(params);

        // The pool starts at Uniswap v3's price unless one is given, with the range centred on it.
        uint160 sqrtPriceX96 = uint160(vm.envOr("INIT_SQRT_PRICE_X96", uint256(0)));
        if (sqrtPriceX96 == 0) (sqrtPriceX96,,,,,,) = IUniswapV3Slot0(UNISWAP_V3_USDC_WETH_005).slot0();
        int24 centre = TickMath.getTickAtSqrtPrice(sqrtPriceX96) / params.tickSpacing * params.tickSpacing;
        int24 halfWidth = int24(int256(vm.envOr("INIT_HALF_WIDTH", uint256(600))));
        hook.initializePool(sqrtPriceX96, centre - halfWidth, centre + halfWidth);
        uint256 shareCap = vm.envOr("SHARE_CAP", uint256(0));
        if (shareCap != 0) hook.setShareCap(shareCap);

        console2.log("PropAmmReference:", address(priceReference));
        if (variant.recenter) {
            console2.log("BlockReference:", address(hookReference));
            console2.log("recentering vault, half-width and least drift (ticks):");
            console2.logInt(variant.halfWidth);
            console2.logInt(variant.minDrift);
        }
        console2.log("CuratedVaultHook:", address(hook));
        console2.log("pool id:");
        console2.logBytes32(PoolId.unwrap(hook.poolId()));
        console2.log("initial tick, range:");
        console2.logInt(centre);
        console2.logInt(centre - halfWidth);
        console2.logInt(centre + halfWidth);
    }

    function _params(address deployer, IPriceReference hookReference)
        internal
        view
        returns (CuratedVaultHook.Params memory)
    {
        return _params(deployer, hookReference, WETH, USDC);
    }

    /// @dev The vault's parameters for the pair of `tokenA` and `tokenB`, in the PoolManager's currency order.
    function _params(address deployer, IPriceReference hookReference, address tokenA, address tokenB)
        internal
        view
        returns (CuratedVaultHook.Params memory)
    {
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return CuratedVaultHook.Params({
            poolManager: IPoolManager(POOL_MANAGER),
            priceReference: hookReference,
            owner: deployer,
            curator: vm.envOr("CURATOR", deployer),
            currency0: Currency.wrap(token0),
            currency1: Currency.wrap(token1),
            fee: uint24(vm.envOr("POOL_FEE", uint256(500))),
            tickSpacing: int24(int256(vm.envOr("POOL_TICK_SPACING", uint256(10)))),
            curatorDelay: uint32(vm.envOr("CURATOR_DELAY", uint256(2 days))),
            minRangeWidth: int24(int256(vm.envOr("MIN_RANGE_WIDTH", uint256(100)))),
            maxRebalancesPerBlock: uint32(vm.envOr("MAX_REBALANCES_PER_BLOCK", uint256(1))),
            minRebalanceInterval: uint32(vm.envOr("MIN_REBALANCE_INTERVAL", uint256(0))),
            deviationCeilingBps: uint16(vm.envOr("DEVIATION_CEILING_BPS", uint256(30))),
            poolDeviationCeilingBps: uint16(vm.envOr("POOL_DEVIATION_CEILING_BPS", uint256(5))),
            insideMarginBps: uint16(vm.envOr("INSIDE_MARGIN_BPS", uint256(20))),
            shortfallCeilingBps: uint16(vm.envOr("SHORTFALL_CEILING_BPS", uint256(10))),
            swapLossCeilingBps: uint16(vm.envOr("SWAP_LOSS_CEILING_BPS", uint256(30))),
            minSwapQuotes: uint8(vm.envOr("MIN_SWAP_QUOTES", uint256(2)))
        });
    }

    /// @dev The USDC/WETH dust of the recentering vault's block reference.
    function _blockReference(PropAmmReference priceReference) internal returns (BlockReference) {
        return _blockReference(
            priceReference, vm.envOr("DUST_WETH", uint256(0.00005 ether)), vm.envOr("DUST_USDC", uint256(0.1e6))
        );
    }

    /// @dev `BLOCK_REFERENCE` when set, which must read `priceReference`; a new one otherwise, whose
    /// reads start with enough gas for two quotes per venue at the reference's `venueGasLimit`, the
    /// 64th each call keeps back and 200,000 for the rest (`BLOCK_REFERENCE_MIN_GAS` overrides it),
    /// and whose wakes count from the dust the aggregator vault sells: `dustBase` of the base token and
    /// `dustQuote` of the quote token.
    function _blockReference(PropAmmReference priceReference, uint256 dustBase, uint256 dustQuote)
        internal
        returns (BlockReference blockReference)
    {
        blockReference = BlockReference(_envAddress("BLOCK_REFERENCE", address(0)));
        if (address(blockReference) == address(0)) {
            (,, uint32 venueGasLimit) = priceReference.config();
            uint256 minReadGas = priceReference.venues().length * 2 * uint256(venueGasLimit) * 64 / 63 + 200_000;
            return new BlockReference(
                priceReference,
                vm.envOr("BLOCK_REFERENCE_MIN_GAS", minReadGas),
                dustBase,
                dustQuote,
                IPoolManager(POOL_MANAGER)
            );
        }
        if (address(blockReference.priceReference()) != address(priceReference)) revert BlockReferenceMismatch();
    }

    /// @dev The hook's permissions live in its address: mine a CREATE2 salt whose address carries
    /// exactly `beforeInitialize` and `beforeAddLiquidity`, and deploy through the deterministic proxy.
    function _deployHook(CuratedVaultHook.Params memory params) internal returns (CuratedVaultHook hook) {
        uint160 flags = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG);
        bytes memory constructorArgs = abi.encode(params);
        (address expected, bytes32 salt) =
            HookMiner.find(CREATE2_DEPLOYER, flags, type(CuratedVaultHook).creationCode, constructorArgs);

        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, type(CuratedVaultHook).creationCode, constructorArgs));
        if (!ok || expected.code.length == 0) revert Create2Failed();
        hook = CuratedVaultHook(expected);
    }

    /// @dev The recentering vault, at an address mined the same way.
    function _deployRecentering(CuratedVaultHook.Params memory params, Variant memory variant)
        internal
        returns (CuratedVaultHook hook)
    {
        uint160 flags = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG);
        bytes memory constructorArgs = abi.encode(params, variant.halfWidth, variant.minDrift);
        bytes memory creationCode = type(RecenteringVaultHook).creationCode;
        (address expected, bytes32 salt) = HookMiner.find(CREATE2_DEPLOYER, flags, creationCode, constructorArgs);

        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, creationCode, constructorArgs));
        if (!ok || expected.code.length == 0) revert Create2Failed();
        hook = CuratedVaultHook(expected);
    }

    /// @dev The five router venues that are cheapest to read; `VENUES` (comma-separated) overrides them.
    function _venues() internal view returns (address[] memory venues) {
        venues = new address[](5);
        venues[0] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE; // Stelaxis
        venues[1] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
        venues[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a; // Bebop
        venues[3] = 0x20861433D9119B866EEB398cb1ad46652A3cF953; // TaurusFi
        venues[4] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3; // El Zorro
        venues = vm.envOr("VENUES", ",", venues);
    }
}
