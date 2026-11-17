// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {MockReference} from "./mocks/MockReference.sol";
import {MockVenue} from "./mocks/MockVenue.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice Random depositors, traders, donors, a curator who signs anything and a reference that
/// moves and disappears.
contract VaultHandler is Test {
    using StateLibrary for IPoolManager;

    CuratedVaultHook public immutable hook;
    MockReference public immutable ref;
    IPoolManager public immutable manager;
    PoolSwapTest public immutable swapRouter;
    PoolKey public key;
    uint256 public immutable curatorKey;
    address[] public actors;

    uint256 public deposits;
    uint256 public withdrawals;
    uint256 public swaps;
    uint256 public rebalances;
    uint256 public refusals;
    uint256 public swapsInRebalances;
    uint256 public valueViolations;
    uint256 public depositViolations;
    uint256 public donations;
    uint256 public donated0;
    uint256 public donated1;
    uint256 public worstLoss;
    MockVenue public immutable venue;
    uint256 public immutable lossCeilingBps;

    constructor(
        CuratedVaultHook hook_,
        MockReference ref_,
        IPoolManager manager_,
        PoolSwapTest swapRouter_,
        uint256 curatorKey_,
        address[] memory actors_,
        MockVenue venue_
    ) {
        venue = venue_;
        lossCeilingBps = hook_.swapLossCeilingBps();
        hook = hook_;
        ref = ref_;
        manager = manager_;
        swapRouter = swapRouter_;
        key = hook_.poolKey();
        curatorKey = curatorKey_;
        actors = actors_;
        IERC20(Currency.unwrap(hook_.currency0())).approve(address(swapRouter_), type(uint256).max);
        IERC20(Currency.unwrap(hook_.currency1())).approve(address(swapRouter_), type(uint256).max);
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    /// @dev One time in eight the shares are the ones whose pro rata liquidity sits at the top of
    /// 256 bits, which nobody can pay for.
    function deposit(uint256 actorSeed, uint256 shares) external {
        address actor = actors[actorSeed % actors.length];
        uint256 supply = hook.totalSupply();
        uint128 liquidity = hook.positionLiquidity();
        shares = bound(shares, 1, supply);
        if ((actorSeed >> 8) % 8 == 0 && liquidity > supply) {
            shares = FullMath.mulDiv(type(uint256).max - (shares % 2 ** 127), supply, liquidity);
        }
        (uint256 before0, uint256 before1) = _balances(actor);
        vm.prank(actor);
        hook.deposit(shares, type(uint256).max, type(uint256).max, actor);
        ++deposits;

        (uint256 after0, uint256 after1) = _balances(actor);
        if (hook.positionLiquidity() < liquidity || (after0 == before0 && after1 == before1)) ++depositViolations;
    }

    /// @dev Tokens sent straight to the vault, by anyone.
    function donate(bool zero, uint256 amount) external {
        IERC20 token = IERC20(Currency.unwrap(zero ? hook.currency0() : hook.currency1()));
        amount = bound(amount, 1, 1e9);
        token.transfer(address(hook), amount);
        if (zero) donated0 += amount;
        else donated1 += amount;
        ++donations;
    }

    function _balances(address account) internal view returns (uint256 balance0, uint256 balance1) {
        balance0 = hook.currency0().balanceOf(account);
        balance1 = hook.currency1().balanceOf(account);
    }

    function withdraw(uint256 actorSeed, uint256 shares) external {
        address actor = actors[actorSeed % actors.length];
        uint256 balance = hook.balanceOf(actor);
        if (balance == 0) return;
        shares = bound(shares, 1, balance);
        vm.prank(actor);
        hook.withdraw(shares, 0, 0, actor);
        ++withdrawals;
    }

    function swap(bool zeroForOne, uint256 amount) external {
        amount = zeroForOne ? bound(amount, 1e6, 5_000e6) : bound(amount, 1e15, 3 ether);
        SwapParams memory params = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(amount),
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(key, params, PoolSwapTest.TestSettings(false, false), "");
        ++swaps;
    }

    /// @dev The reference catches up with the pool's price, as when arbitrage has closed the gap.
    function alignReference() public {
        (uint160 target,,,) = manager.getSlot0(key.toId());
        // The pool price falls as the mid rises (the base is currency1): binary search.
        (uint256 lo, uint256 hi) = (1e6, 1e13);
        while (hi - lo > 1) {
            uint256 midpoint = (lo + hi) / 2;
            if (hook.referenceSqrtPriceX96(midpoint) > target) lo = midpoint;
            else hi = midpoint;
        }
        ref.setMid(hi);
    }

    function moveReference(uint256 bps, bool up) external {
        bps = bound(bps, 1, 60);
        uint256 mid = ref.mid();
        ref.setMid(up ? mid + mid * bps / 10_000 : mid - mid * bps / 10_000);
    }

    /// @dev Gone one time in four.
    function setReferenceAvailable(uint256 seed) external {
        ref.setAvailable(seed % 4 != 0);
    }

    /// @dev The curator signs a range anywhere within 40 bps of the reference, in either bound mode,
    /// and half the time a swap of up to a third of one side of the inventory, with any tolerance.
    /// The venue quotes up to 25 bps either side of the reference and holds back up to 15 bps of
    /// what it quotes. Some intents are refused, the rest execute.
    function rebalance(int256 offset, uint256 halfWidth, uint256 swapSeed) external {
        vm.roll(block.number + 1);
        // Two times in three the reference and the pool agree when the curator acts.
        if ((swapSeed >> 100) % 3 != 0) alignReference();
        uint256 mid = ref.mid();
        if (hook.referenceSqrtPriceX96(mid) == 0) return;
        ICuratedVault.RebalanceIntent memory intent = _intent(mid, offset, halfWidth, swapSeed);

        uint256 valueBefore = _valueAt(mid);
        uint256 swapValue = intent.swapZeroForOne ? intent.swapAmountIn : intent.swapAmountIn * mid / 1e18;

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(curatorKey, hook.hashIntent(intent));
        (bool executed,) = hook.tryRebalance(intent, abi.encodePacked(r, s, v));
        if (!executed) {
            ++refusals;
            return;
        }
        ++rebalances;
        if (intent.swapAmountIn != 0) ++swapsInRebalances;

        // A rebalance gives up at most the deployment's ceiling on what it swapped. Without a swap
        // it gives up nothing (two units of rounding per currency, priced at the mid).
        uint256 valueAfter = _valueAt(mid);
        uint256 allowed = swapValue * lossCeilingBps / 10_000 + 4 + 4 * mid / 1e18;
        if (valueAfter + allowed < valueBefore) {
            ++valueViolations;
            worstLoss = valueBefore - valueAfter;
        }
    }

    /// @dev The vault's value in currency0 at the reference mid (currency1 is the reference's base).
    function _valueAt(uint256 mid) internal view returns (uint256) {
        (uint256 total0, uint256 total1) = hook.totalAssets();
        return total0 + total1 * mid / 1e18;
    }

    function _intent(uint256 mid, int256 offset, uint256 halfWidth, uint256 swapSeed)
        internal
        returns (ICuratedVault.RebalanceIntent memory intent)
    {
        int24 spacing = hook.tickSpacing();
        int24 centre = TickMath.getTickAtSqrtPrice(hook.referenceSqrtPriceX96(mid)) / spacing * spacing;
        centre += int24(bound(offset, -4, 4)) * spacing;
        int24 half = int24(int256(bound(halfWidth, 5, 80))) * spacing;

        intent.tickLower = centre - half;
        intent.tickUpper = centre + half;
        intent.boundMode = swapSeed % 5 == 0 ? ICuratedVault.BoundMode.Inside : ICuratedVault.BoundMode.Centre;
        intent.maxDeviationBps = 10_000;
        intent.deadline = uint48(block.timestamp + 60);
        intent.nonce = hook.nonce();
        if (swapSeed % 2 != 0) return intent;

        (uint256 total0, uint256 total1) = hook.totalAssets();
        intent.swapZeroForOne = (swapSeed >> 1) % 2 == 0;
        intent.swapAmountIn = bound(swapSeed >> 8, 0, (intent.swapZeroForOne ? total0 : total1) / 3);
        intent.maxShortfallBps = uint16(bound(swapSeed >> 40, 0, 10_000));
        uint256 halfSpread = mid * bound(swapSeed >> 56, 0, 25) / 10_000;
        venue.setPrices(mid - halfSpread, mid + halfSpread);
        venue.setDeliverBps(10_000 - bound(swapSeed >> 72, 0, 15));
    }
}

contract CuratedVaultHookInvariantTest is VaultSetup {
    using StateLibrary for IPoolManager;

    VaultHandler internal handler;
    address[] internal actors;

    function setUp() public {
        _deployVault(false);
        _seed(alice);
        actors.push(alice);
        actors.push(bob);

        // A venue with inventory in both tokens, behind the mock reference. The handler owns its prices.
        MockVenue venue = new MockVenue(Currency.unwrap(currency1), MID, MID);
        IERC20(Currency.unwrap(currency0)).transfer(address(venue), 1e30);
        IERC20(Currency.unwrap(currency1)).transfer(address(venue), 1e30);
        ref.setSwapVenue(address(venue), 2);

        handler = new VaultHandler(hook, ref, manager, swapRouter, curatorKey, actors, venue);
        IERC20(Currency.unwrap(currency0)).transfer(address(handler), 1e30);
        IERC20(Currency.unwrap(currency1)).transfer(address(handler), 1e30);
        targetContract(address(handler));
    }

    /// @dev Every depositor can leave with everything they hold, in any state the vault reaches,
    /// with the reference gone.
    function invariant_everyDepositorCanExit() public {
        ref.setReverting(true);
        for (uint256 i; i < actors.length; ++i) {
            uint256 shares = hook.balanceOf(actors[i]);
            if (shares == 0) continue;
            vm.prank(actors[i]);
            hook.withdraw(shares, 0, 0, actors[i]);
            assertEq(hook.balanceOf(actors[i]), 0);
        }
        // Only the locked shares remain.
        assertEq(hook.totalSupply(), hook.MINIMUM_SHARES());
    }

    /// @dev The vault's position is all the liquidity the pool has.
    function invariant_vaultIsTheOnlyLiquidity() public view {
        uint128 active = manager.getLiquidity(poolKey.toId());
        uint128 position = hook.positionLiquidity();
        (, int24 tick,,) = manager.getSlot0(poolKey.toId());
        if (tick >= hook.tickLower() && tick < hook.tickUpper()) {
            assertEq(active, position);
        } else {
            assertEq(active, 0);
        }
    }

    /// @dev Shares are held by the depositors and the dead address, and nobody else.
    function invariant_sharesAreAccountedFor() public view {
        uint256 held = hook.balanceOf(0x000000000000000000000000000000000000dEaD);
        for (uint256 i; i < actors.length; ++i) {
            held += hook.balanceOf(actors[i]);
        }
        assertEq(held, hook.totalSupply());
    }

    /// @dev The range respects the deployment's caps whatever the curator signed.
    function invariant_rangeRespectsTheCaps() public view {
        assertGe(hook.tickUpper() - hook.tickLower(), MIN_RANGE_WIDTH);
        assertEq(hook.tickLower() % SPACING, 0);
        assertEq(hook.tickUpper() % SPACING, 0);
    }

    /// @dev No executed rebalance lowered the vault's value at the reference mid by more than the
    /// deployment's ceiling on the amount it swapped, whatever shortfall the curator signed for and
    /// however much the venue held back.
    function invariant_rebalanceLossIsBounded() public view {
        assertEq(handler.valueViolations(), 0, "a rebalance lost more than the ceiling");
    }

    /// @dev No deposit took liquidity out of the position or minted shares for nothing.
    function invariant_depositsPayForTheirShares() public view {
        assertEq(handler.depositViolations(), 0, "a deposit removed liquidity or paid nothing");
    }

    /// @dev The vault's account of its idle balances is its token balance less exactly what was
    /// sent to it from outside: nothing it did went unbooked, and nothing sent to it was booked.
    function invariant_idleAccountIsTheBalanceLessWhatWasSent() public view {
        (uint256 idle0, uint256 idle1) = hook.idleBalances();
        assertEq(idle0 + handler.donated0(), currency0.balanceOf(address(hook)));
        assertEq(idle1 + handler.donated1(), currency1.balanceOf(address(hook)));
    }

    /// @dev What the run exercised, shown by `forge test -vv`.
    function afterInvariant() public view {
        console2.log("deposits, withdrawals, swaps:", handler.deposits(), handler.withdrawals(), handler.swaps());
        console2.log("rebalances executed, refused:", handler.rebalances(), handler.refusals());
        console2.log("donations:", handler.donations());
        console2.log("of which with an inventory swap:", handler.swapsInRebalances());
    }
}
