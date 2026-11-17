// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {MockVenue} from "./mocks/MockVenue.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice The vault over a real `PropAmmReference` and mock venues: what the people who deployed
/// them, and the venues themselves, can and cannot do to a rebalance.
contract CuratedVaultHookReferenceTest is VaultSetup {
    using StateLibrary for IPoolManager;

    IERC20 token0;
    IERC20 token1;
    PropAmmReference venueRef;
    MockVenue[] venues;

    /// @dev `honest` venues one basis point either side of `MID`, with inventory, then `extra`.
    /// Quorum of three, tolerance 50 bps.
    function _deployOver(uint256 honest, address[] memory extra) internal {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        token0 = IERC20(Currency.unwrap(currency0));
        token1 = IERC20(Currency.unwrap(currency1));
        curator = vm.addr(curatorKey);

        address[] memory list = new address[](honest + extra.length);
        for (uint256 i; i < honest; ++i) {
            list[i] = address(_venueAt(MID));
        }
        for (uint256 i; i < extra.length; ++i) {
            list[honest + i] = extra[i];
        }
        venueRef = new PropAmmReference(
            address(token1), address(token0), 1 ether, list, PropAmmReference.Config(50, 3, 350_000)
        );
        hook = _deployHook(manager, IPriceReference(address(venueRef)), address(this), curator, currency0, currency1);
        poolKey = hook.poolKey();
        int24 centre = _refTick(MID);
        hook.initializePool(hook.referenceSqrtPriceX96(MID), centre - HALF_WIDTH, centre + HALF_WIDTH);
        _fund(alice);
        _fund(bob);
    }

    function _venueAt(uint256 mid) internal returns (MockVenue venue) {
        venue = new MockVenue(address(token1), mid - mid / 10_000, mid + mid / 10_000);
        token0.transfer(address(venue), 1e30);
        token1.transfer(address(venue), 1e30);
        venues.push(venue);
    }

    function _value(uint256 amount0, uint256 amount1) internal pure returns (uint256) {
        return amount0 + FullMath.mulDiv(amount1, MID, 1e18);
    }

    /// @dev What alice's shares pay out, valued at `MID`, without changing state.
    function _aliceExitValue() internal returns (uint256 value) {
        uint256 snapshot = vm.snapshotState();
        uint256 held = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(held, 0, 0, alice);
        value = _value(out0, out1);
        vm.revertToState(snapshot);
    }

    //-------------------------------//
    // The deployer, after deploying //
    //-------------------------------//

    /// @dev The owner of the vault appoints a curator of their own, walks the pool a hundred times
    /// away from the market and signs for a range and a swap there. The venues behind the
    /// reference are the ones it was deployed with, so the reference still says the market's
    /// price and the intent is refused.
    function test_deployer_ownerAndNewCuratorCannotMoveTheReference() public {
        _deployOver(3, new address[](0));
        _seed(alice);

        uint256 key = 0xBAD;
        hook.setCurator(vm.addr(key));
        int24 fakeTick = _floor(_refTick(MID) - 46_000);
        _movePool(fakeTick);
        uint256 exitValue = _aliceExitValue();

        // There is nothing to call on the reference that would make it say otherwise.
        (bool ok,) = address(venueRef).call(abi.encodeWithSignature("setVenues(address[])", new address[](0)));
        assertFalse(ok);
        (ok,) = address(venueRef)
            .call(
                abi.encodeWithSignature("setConfig((uint16,uint8,uint32))", PropAmmReference.Config(10_000, 1, 350_000))
            );
        assertFalse(ok);

        (uint256 total0,) = hook.totalAssets();
        ICuratedVault.RebalanceIntent memory intent = _intent(fakeTick, 50);
        intent.swapZeroForOne = true;
        intent.swapAmountIn = total0;
        bytes memory signature = _sign(intent, key);
        vm.expectRevert(
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.RangeOffReference)
        );
        hook.rebalance(intent, signature);

        assertEq(_aliceExitValue(), exitValue);
    }
}
