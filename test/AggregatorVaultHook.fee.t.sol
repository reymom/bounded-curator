// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {AggregatorLib} from "../src/libraries/AggregatorLib.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";
import {VaultValue} from "./utils/VaultValue.sol";

/// @notice The depositors' share of what the makers pay, and the protocol fee the hook accepts.
contract AggregatorFeeTest is AggregatorSetup {
    using StateLibrary for IPoolManager;

    function setUp() public {
        _deployAggregator();
        _seed(alice);
    }

    function _value() internal view returns (uint256) {
        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        (uint256 amount0, uint256 amount1) = VaultValue.assets(manager, vault);
        return VaultValue.at(amount0, amount1, reading.mid);
    }

    //------------------------//
    // The depositors' share  //
    //------------------------//

    /// @dev A sale of currency1 filled by a maker: the position's fees in currency0 rise by one
    /// basis point of what the maker paid, the swapper receives the rest, and the vault's value at
    /// the mid rises by that share. One unit is lost to the fee accounting's rounding.
    function test_share_sellingCurrency1_thePositionsFeesRiseByTheShareOfWhatTheMakerPaid() public {
        _readFirst();
        uint256 makerOut = 5 ether * makers[0].bid() / 1e18;
        uint256 share = makerOut * LP_SHARE_BPS / 10_000;
        assertEq(share, 899_982);
        (uint256 fees0, uint256 fees1) = VaultValue.uncollectedFees(manager, vault);
        uint256 value = _value();

        BalanceDelta delta = _swap(false, 5 ether);

        (uint256 fees0After, uint256 fees1After) = VaultValue.uncollectedFees(manager, vault);
        assertApproxEqAbs(fees0After - fees0, share, 1, "s x makerOut, in the output currency");
        assertEq(fees1After, fees1);
        assertEq(delta.amount0(), int256(makerOut - share));
        assertApproxEqAbs(_value() - value, share, 1, "the vault's value rises by the share");
    }

    function test_share_sellingCurrency0_isPaidInCurrency1() public {
        _readFirst();
        uint256 makerOut = 9_000e6 * 1e18 / makers[0].ask();
        uint256 share = makerOut * LP_SHARE_BPS / 10_000;
        (uint256 fees0, uint256 fees1) = VaultValue.uncollectedFees(manager, vault);

        BalanceDelta delta = _swap(true, 9_000e6);

        (uint256 fees0After, uint256 fees1After) = VaultValue.uncollectedFees(manager, vault);
        assertEq(fees0After, fees0);
        assertApproxEqAbs(fees1After - fees1, share, 1);
        assertEq(delta.amount1(), int256(makerOut - share));
    }

    /// @dev The first swap of a block: the share is on everything the makers paid, dust legs included.
    function test_share_countsTheDustLegs() public {
        uint256 makerOut = (5 ether - MAKERS * DUST1) * makers[0].bid() / 1e18;
        for (uint256 i; i < MAKERS; ++i) {
            makerOut += DUST1 * makers[i].bid() / 1e18;
        }
        (uint256 fees0,) = VaultValue.uncollectedFees(manager, vault);

        BalanceDelta delta = _swap(false, 5 ether);

        (uint256 fees0After,) = VaultValue.uncollectedFees(manager, vault);
        assertApproxEqAbs(fees0After - fees0, makerOut * LP_SHARE_BPS / 10_000, 1);
        assertEq(delta.amount0(), int256(_net(makerOut)));
    }

    /// @dev The share reaches a depositor as the position's fees do: a withdrawal after the swap
    /// pays that much more than one before it.
    function test_share_isWithdrawnByTheDepositors() public {
        _readFirst();
        uint256 shares = vault.balanceOf(alice);
        uint256 state = vm.snapshotState();
        vm.prank(alice);
        (uint256 before0, uint256 before1) = vault.withdraw(shares, 0, 0, alice);
        vm.revertToState(state);

        _swap(false, 5 ether);
        vm.prank(alice);
        (uint256 after0, uint256 after1) = vault.withdraw(shares, 0, 0, alice);

        uint256 share = _bid(5 ether) * LP_SHARE_BPS / 10_000;
        // Alice holds all the shares but the locked minimum.
        assertApproxEqAbs(after0 - before0, share, 3);
        assertEq(after1, before1);
    }

    /// @dev Bob deposits half the vault just before a large swap and withdraws just after. He
    /// takes his pro rata part of that swap's share and nothing of anybody's principal.
    function test_share_aDepositAroundOneSwapTakesItsProRataPartOnly() public {
        _readFirst();
        uint256 shares = vault.totalSupply();
        vm.prank(bob);
        (uint256 paid0, uint256 paid1) = vault.deposit(shares, type(uint256).max, type(uint256).max, bob);

        _swap(false, 20 ether);
        vm.prank(bob);
        (uint256 got0, uint256 got1) = vault.withdraw(shares, 0, 0, bob);

        uint256 share = _bid(20 ether) * LP_SHARE_BPS / 10_000;
        assertLe(got1, paid1);
        assertLe(got0, paid0 + share / 2 + 1);
        assertGe(got0 + 2, paid0 + share / 2 - 1);
    }

    /// @dev A pool with no liquidity in range cannot receive a donation: nothing is taken and the
    /// swapper receives all the makers paid.
    function test_share_noLiquidityInRange_nothingIsTaken() public {
        vm.pauseGasMetering();
        _deployAggregator();
        vm.resumeGasMetering();
        assertEq(manager.getLiquidity(poolKey.toId()), 0);
        _readFirst();

        BalanceDelta delta = _swap(false, 1 ether);
        assertEq(delta.amount0(), int256(_bid(1 ether)));
    }

    function test_aggregation_isWhatTheVaultWasDeployedWith() public view {
        (uint256 lpShareBps, uint256 legGas, uint256 dust0, uint256 dust1, uint256 poolBound, uint256 maxMoveBps) =
            AggregatorLib.unpack(vault.aggregation());
        assertEq(lpShareBps, LP_SHARE_BPS);
        assertEq(legGas, LEG_GAS);
        assertEq(dust0, DUST0);
        assertEq(dust1, DUST1);
        assertEq(poolBound, uint256(int256(RECENTER_POOL_BOUND)));
        assertEq(maxMoveBps, MAX_RECENTER_MOVE_BPS);
    }

    function _bid(uint256 amountIn) internal view returns (uint256) {
        return amountIn * makers[0].bid() / 1e18;
    }

    //-------------------//
    // The protocol fee  //
    //-------------------//

    function test_getProtocolFee_isTheHooklessPoolsFee() public {
        assertEq(vault.getProtocolFee(poolKey), 0, "none set");

        // 1 bp selling currency0, 0.5 bp selling currency1, on the pool without a hook.
        uint24 packed = (uint24(50) << 12) | 100;
        vm.prank(feeController);
        manager.setProtocolFee(hooklessKey, packed);
        assertEq(vault.getProtocolFee(poolKey), packed);

        // Staticcalled, as a router or a fee controller would.
        (bool ok, bytes memory result) =
            address(vault).staticcall(abi.encodeCall(AggregatorVaultHook.getProtocolFee, (poolKey)));
        assertTrue(ok);
        assertEq(abi.decode(result, (uint24)), packed);
    }

    function test_getProtocolFee_anotherPool_isZero() public {
        vm.prank(feeController);
        manager.setProtocolFee(hooklessKey, 100);
        assertEq(vault.getProtocolFee(hooklessKey), 0);
        PoolKey memory other = poolKey;
        other.fee = 3000;
        assertEq(vault.getProtocolFee(other), 0);
    }

    /// @dev The fee controller sets that fee on the vault's pool. The position's part of a split
    /// swap is sized with the pool's fee and the protocol's together: the swap takes exactly its
    /// input, the pool stops where one more unit pays what the maker's does, and the protocol's
    /// fee accrues on the pool's part only.
    function test_protocolFee_isChargedOnThePositionsPartOnly() public {
        vm.prank(feeController);
        manager.setProtocolFee(poolKey, 100);
        uint256 mid = MID - MID / 100_000;
        for (uint256 i; i < MAKERS; ++i) {
            makers[i].setPrices(mid - mid * 9 / 10_000, mid + mid * 9 / 10_000);
        }
        _readFirst();
        uint256 amountIn = 1_800e6;

        BalanceDelta delta = _swap(true, amountIn);

        assertEq(delta.amount0(), -int256(amountIn));
        uint256 toPool = amountIn - makers[0].lastAmountIn();
        assertGt(toPool, 0);
        assertLt(toPool, amountIn);
        // 1 bp of the pool's part, rounded down at each step of the swap.
        assertApproxEqAbs(manager.protocolFeesAccrued(currency0), toPool / 10_000, 1);

        // The swap fee is the protocol's 100 and the pool's 500 on what is left: 599.95.
        uint160 price = _poolPrice();
        uint256 poolPays =
            FullMath.mulDiv(FullMath.mulDiv(uint256(price), price, 1 << 96), 1e18 * (1e6 - 600), 1e6 << 96);
        assertApproxEqRel(poolPays, _net(1e36 / makers[0].ask()), 1e12);
    }
}
