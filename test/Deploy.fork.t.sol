// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {Deploy} from "../script/Deploy.s.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {RecenteringVaultHook} from "../src/RecenteringVaultHook.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

/// @notice The deployment script on a mainnet fork.
contract DeployForkTest is TitanFixture {
    using StateLibrary for IPoolManager;

    Fixture fixture;
    Deploy script;

    function setUp() public {
        fixture = _loadFixture("test/fixtures/titan_26431093.json");
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        script = new Deploy();
    }

    function test_fork_deploy_referenceHookAndPool() public {
        (PropAmmReference priceReference, CuratedVaultHook hook) = script.deploy(address(script));

        // The mined address carries the two permissions and nothing else.
        assertEq(
            uint160(address(hook)) & Hooks.ALL_HOOK_MASK,
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG)
        );
        assertEq(address(hook.priceReference()), address(priceReference));
        assertEq(hook.owner(), address(script));
        assertEq(priceReference.venues().length, 5);
        assertFalse(hook.baseIsCurrency0());

        // The pool exists at Uniswap v3's price, inside the initial range.
        assertTrue(hook.initialized());
        (uint160 sqrtPriceX96, int24 tick,,) = IPoolManager(script.POOL_MANAGER()).getSlot0(hook.poolId());
        (uint160 v3SqrtPriceX96,,,,,,) = IV3(script.UNISWAP_V3_USDC_WETH_005()).slot0();
        assertEq(sqrtPriceX96, v3SqrtPriceX96);
        assertGt(tick, hook.tickLower());
        assertLt(tick, hook.tickUpper());

        // On the state the next block was built on, the deployed reference reads.
        _applyOverrides(fixture);
        (bool ok, IPriceReference.Reading memory reading) = priceReference.tryRead();
        assertTrue(ok);
        assertEq(reading.venuesUsed, 5);
    }

    /// @dev The variant: a recentering vault over a block reference of the same reference, at an
    /// address with the same two permissions.
    function test_fork_deployVariant_recenteringVaultOverABlockReference() public {
        (PropAmmReference priceReference, CuratedVaultHook hook) =
            script.deployVariant(address(script), Deploy.Variant({recenter: true, halfWidth: 600, minDrift: 300}));
        RecenteringVaultHook vault = RecenteringVaultHook(address(hook));

        assertEq(
            uint160(address(hook)) & Hooks.ALL_HOOK_MASK,
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG)
        );
        BlockReference blockReference = vault.blockReference();
        assertEq(address(hook.priceReference()), address(blockReference));
        assertEq(address(blockReference.priceReference()), address(priceReference));
        assertEq(vault.recenterHalfWidth(), 600);
        assertEq(vault.recenterMinDrift(), 300);
        assertTrue(hook.initialized());

        // On the state the next block was built on, the block reference reads the five venues, and
        // a range just centred on Uniswap v3's price is not yet due for a recentre.
        _applyOverrides(fixture);
        (bool ok, BlockReference.BlockReading memory reading) = blockReference.read();
        assertTrue(ok);
        assertEq(reading.venuesUsed, 5);
        vm.expectPartialRevert(RecenteringVaultHook.RecenterNotDue.selector);
        vault.recenter();
    }

    function test_run_refusesAnythingButALocalChain() public {
        vm.expectRevert(abi.encodeWithSelector(Deploy.LocalChainOnly.selector, 1));
        script.run();
    }
}

interface IV3 {
    function slot0() external view returns (uint160 sqrtPriceX96, int24, uint16, uint16, uint16, uint8, bool);
}
