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

/// @notice Deploys the price reference, the vault hook at a mined address, and its USDC/WETH pool.
/// See script/README.md.
/// @dev `run` refuses any chain but 31337 unless `DEPLOY_MAINNET=true` is set. Every parameter has a
/// default and an environment override. `RECENTER=true` deploys the recentering vault instead.
/// `runAggregator` deploys the aggregator vault over a reference that is already deployed.
contract Deploy is Script {
    /// @dev The deterministic deployment proxy `forge script` and anvil both use for CREATE2.
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address public constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    /// @dev Uniswap v3 USDC/WETH 0.05%: the same token order as the new pool, so its sqrt price
    /// is a starting price for it.
    address public constant UNISWAP_V3_USDC_WETH_005 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;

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

    /// @notice The aggregator's own reference: the five makers whose dust sale fills in the blocks Titan
    /// builds (Goliath, Bebop, El Zorro, Kipseli, Tempest), quorum 3, outliers beyond
    /// `AGG_TOLERANCE_BPS` (default 20) dropped, the live reference's base amount and venue gas.
    /// `runAggregator` deploys it unless `REFERENCE` names one; the live vault keeps `LIVE_REFERENCE`.
    /// With all of a reference's venues needed for a woken reading, fewer and steadier makers wake it.
    function deployAggregatorReference() public returns (PropAmmReference) {
        address[] memory list = new address[](5);
        list[0] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
        list[1] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a; // Bebop
        list[2] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3; // El Zorro
        list[3] = 0x71e790dd841c8A9061487cb3E78C288E75cE0B3d; // Kipseli
        list[4] = 0x00000003f1ec2379e79F58E12EC6C4F51Ee92149; // Tempest
        return new PropAmmReference(
            WETH,
            USDC,
            1 ether,
            list,
            PropAmmReference.Config(uint16(vm.envOr("AGG_TOLERANCE_BPS", uint256(20))), 3, 350_000)
        );
    }

    /// @notice The aggregator deployment: a block reference over `priceReference` (`BLOCK_REFERENCE`
    /// reuses one), the swap library, which `forge` deploys and links, the aggregator vault at an
    /// address mined for its four permissions, and its USDC/WETH pool.
    /// @dev The pool starts at the reference's reading of this block when there is one, which
    /// needs the makers' quotes of the block; otherwise at Uniswap v3's price, unless
    /// `INIT_SQRT_PRICE_X96` gives one. The first recentre moves it to the reference either way.
    /// The swap path's values: `LP_SHARE_BPS` (default 1), `LEG_GAS` (500,000), `DUST_USDC`
    /// (0.1 USDC) and `DUST_WETH` (0.00005 WETH) sold to each maker by the first swap of a block,
    /// and `RECENTER_POOL_BOUND` (default the recentre's drift): the ticks between the pool's price
    /// and the reading beyond which a recentre is due on that alone, and `MAX_RECENTER_MOVE_BPS`
    /// (default 500): the most one recentre may move the range's centre, in basis points of price.
    /// The Uniswap v3 side: the pool is the USDC/WETH 0.05% one, `EDGE_BPS` (default 4) and
    /// `PREMIUM_GAS` (default 1,300,000) set the swap size from which the fresh path is tried at a
    /// gas price, and `SWAP_GAS_RESERVE` is the gas that must be left when it is: by default the
    /// block reference's read floor plus 2,050,000, which is 765,000 over what a fill with the
    /// aggregator's five makers needed beyond the floor, measured on a fork.
    function deployAggregator(address deployer, PropAmmReference priceReference)
        public
        returns (BlockReference blockReference, AggregatorVaultHook hook)
    {
        blockReference = _blockReference(priceReference);
        CuratedVaultHook.Params memory params = _params(deployer, blockReference);
        int24 halfWidth = int24(int256(vm.envOr("INIT_HALF_WIDTH", uint256(600))));
        hook = _deployAggregator(params, halfWidth);

        uint160 sqrtPriceX96 = uint160(vm.envOr("INIT_SQRT_PRICE_X96", uint256(0)));
        bool atReference;
        if (sqrtPriceX96 == 0) {
            BlockReference.BlockReading memory reading;
            (atReference, reading) = _readInSimulation(blockReference);
            sqrtPriceX96 = reading.sqrtPriceX96;
        }
        if (sqrtPriceX96 == 0) (sqrtPriceX96,,,,,,) = IUniswapV3Slot0(UNISWAP_V3_USDC_WETH_005).slot0();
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

    /// @dev The aggregator vault's address carries the vault's two permissions, `beforeSwap` and
    /// its return delta. It recentres on ranges of `RECENTER_HALF_WIDTH` (default `halfWidth`)
    /// once the reference has moved `RECENTER_MIN_DRIFT` (default half of it).
    function _deployAggregator(CuratedVaultHook.Params memory params, int24 halfWidth)
        internal
        returns (AggregatorVaultHook hook)
    {
        uint256 minReadGas = BlockReference(address(params.priceReference)).minReadGas();
        int24 recenterHalfWidth = int24(int256(_envUint("RECENTER_HALF_WIDTH", uint256(int256(halfWidth)))));
        uint256 minDrift = _envUint("RECENTER_MIN_DRIFT", uint256(int256(recenterHalfWidth / 2)));
        bytes memory constructorArgs = abi.encode(
            params,
            recenterHalfWidth,
            int24(int256(minDrift)),
            AggregatorVaultHook.Aggregation({
                lpShareBps: vm.envOr("LP_SHARE_BPS", uint256(1)),
                legGas: vm.envOr("LEG_GAS", uint256(500_000)),
                dust0: vm.envOr("DUST_USDC", uint256(0.1e6)),
                dust1: vm.envOr("DUST_WETH", uint256(0.00005 ether)),
                recenterPoolBound: _envUint("RECENTER_POOL_BOUND", minDrift),
                maxRecenterMoveBps: vm.envOr("MAX_RECENTER_MOVE_BPS", uint256(500)),
                v3Pool: UNISWAP_V3_USDC_WETH_005,
                edgeBps: vm.envOr("EDGE_BPS", uint256(4)),
                premiumGas: vm.envOr("PREMIUM_GAS", uint256(1_300_000)),
                swapGasReserve: _envUint("SWAP_GAS_RESERVE", minReadGas + 2_050_000)
            })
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
        return CuratedVaultHook.Params({
            poolManager: IPoolManager(POOL_MANAGER),
            priceReference: hookReference,
            owner: deployer,
            curator: vm.envOr("CURATOR", deployer),
            currency0: Currency.wrap(USDC),
            currency1: Currency.wrap(WETH),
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

    /// @dev `BLOCK_REFERENCE` when set, which must read `priceReference`; a new one otherwise, whose
    /// reads start with enough gas for two quotes per venue at the reference's `venueGasLimit`, the
    /// 64th each call keeps back and 200,000 for the rest (`BLOCK_REFERENCE_MIN_GAS` overrides it),
    /// and whose wakes count from the dust the aggregator vault sells (`DUST_WETH`, `DUST_USDC`).
    function _blockReference(PropAmmReference priceReference) internal returns (BlockReference blockReference) {
        blockReference = BlockReference(_envAddress("BLOCK_REFERENCE", address(0)));
        if (address(blockReference) == address(0)) {
            (,, uint32 venueGasLimit) = priceReference.config();
            uint256 minReadGas = priceReference.venues().length * 2 * uint256(venueGasLimit) * 64 / 63 + 200_000;
            // A wake counts when it sells the dust the aggregator vault sells, of WETH or of USDC.
            return new BlockReference(
                priceReference,
                vm.envOr("BLOCK_REFERENCE_MIN_GAS", minReadGas),
                vm.envOr("DUST_WETH", uint256(0.00005 ether)),
                vm.envOr("DUST_USDC", uint256(0.1e6)),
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
