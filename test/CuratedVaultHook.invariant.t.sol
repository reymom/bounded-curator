// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {MockReference} from "./mocks/MockReference.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice Random depositors, traders, a curator who signs anything and a reference that moves and disappears.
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

    constructor(
        CuratedVaultHook hook_,
        MockReference ref_,
        IPoolManager manager_,
        PoolSwapTest swapRouter_,
        uint256 curatorKey_,
        address[] memory actors_
    ) {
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

    function deposit(uint256 actorSeed, uint256 shares) external {
        address actor = actors[actorSeed % actors.length];
        shares = bound(shares, 1, hook.totalSupply());
        vm.prank(actor);
        hook.deposit(shares, type(uint256).max, type(uint256).max, actor);
        ++deposits;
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

    function moveReference(uint256 bps, bool up) external {
        bps = bound(bps, 1, 200);
        uint256 mid = ref.mid();
        ref.setMid(up ? mid + mid * bps / 10_000 : mid - mid * bps / 10_000);
    }

    function setReferenceAvailable(bool available) external {
        ref.setAvailable(available);
    }

    /// @dev The curator signs a range anywhere within 60 bps of the reference: some intents are
    /// refused, the rest execute.
    function rebalance(int256 offset, uint256 halfWidth) external {
        vm.roll(block.number + 1);
        uint160 refSqrtPriceX96 = hook.referenceSqrtPriceX96(ref.mid());
        if (refSqrtPriceX96 == 0) return;
        int24 spacing = hook.tickSpacing();
        int24 centre = TickMath.getTickAtSqrtPrice(refSqrtPriceX96) / spacing * spacing;
        centre += int24(bound(offset, -6, 6)) * spacing;
        int24 half = int24(int256(bound(halfWidth, 5, 80))) * spacing;

        CuratedVaultHook.RebalanceIntent memory intent = CuratedVaultHook.RebalanceIntent({
            tickLower: centre - half,
            tickUpper: centre + half,
            maxDeviationBps: 10_000,
            deadline: uint48(block.timestamp + 60),
            nonce: hook.nonce()
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(curatorKey, hook.hashIntent(intent));
        (bool executed,) = hook.tryRebalance(intent, abi.encodePacked(r, s, v));
        if (executed) ++rebalances;
        else ++refusals;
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

        handler = new VaultHandler(hook, ref, manager, swapRouter, curatorKey, actors);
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

    /// @dev What the run exercised, shown by `forge test -vv`.
    function afterInvariant() public view {
        console2.log("deposits, withdrawals, swaps:", handler.deposits(), handler.withdrawals(), handler.swaps());
        console2.log("rebalances executed, refused:", handler.rebalances(), handler.refusals());
    }
}
