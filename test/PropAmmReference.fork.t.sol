// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {IPropAMM} from "../src/interfaces/IPropAMM.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

interface IUniswapV3PoolSlot0 {
    function slot0() external view returns (uint160 sqrtPriceX96, int24, uint16, uint16, uint16, uint8, bool);
}

interface IChainlinkFeed {
    function latestRoundData() external view returns (uint80, int256 answer, uint256, uint256 updatedAt, uint80);
}

/// @notice The reference against the nine venues of LambdaClass's PropAMMRouter on a mainnet fork,
/// with the state Titan was building the next block on (fixture) and without it.
/// @dev Needs an archive RPC until Foundry has cached the pinned block. `MAINNET_RPC_URL` overrides
/// the `mainnet` endpoint of foundry.toml.
contract PropAmmReferenceForkTest is TitanFixture {
    string constant FIXTURE = "test/fixtures/titan_26431093.json";

    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant UNISWAP_V3_USDC_WETH_005 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    address constant CHAINLINK_ETH_USD = 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419;

    uint256 constant BASE_AMOUNT = 1 ether;
    uint256 constant VENUE_COUNT = 9;
    uint16 constant MAX_DEVIATION_BPS = 50;
    uint8 constant MIN_VENUES = 3;
    uint32 constant VENUE_GAS = 350_000;

    Fixture fixture;
    PropAmmReference ref;

    function setUp() public {
        fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);

        (address[] memory list,) = _venues();
        ref = new PropAmmReference(
            WETH, USDC, BASE_AMOUNT, list, PropAmmReference.Config(MAX_DEVIATION_BPS, MIN_VENUES, VENUE_GAS)
        );
    }

    function _referenceOver(address[] memory list) internal returns (PropAmmReference) {
        return new PropAmmReference(
            WETH, USDC, BASE_AMOUNT, list, PropAmmReference.Config(MAX_DEVIATION_BPS, MIN_VENUES, VENUE_GAS)
        );
    }

    function _venues() internal pure returns (address[] memory list, string[] memory names) {
        list = new address[](VENUE_COUNT);
        names = new string[](VENUE_COUNT);
        (list[0], names[0]) = (0x5979458912F80B96d30D4220af8E2e4925A33320, "Fermi");
        (list[1], names[1]) = (0x71e790dd841c8A9061487cb3E78C288E75cE0B3d, "Kipseli");
        (list[2], names[2]) = (0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a, "Bebop");
        (list[3], names[3]) = (0x00000003f1ec2379e79F58E12EC6C4F51Ee92149, "Tempest");
        (list[4], names[4]) = (0x20861433D9119B866EEB398cb1ad46652A3cF953, "TaurusFi");
        (list[5], names[5]) = (0x99Ab7c1C5eab47801F7937075998527a550fbA8a, "Metric");
        (list[6], names[6]) = (0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3, "El Zorro");
        (list[7], names[7]) = (0x77047Af6CD8f7f84d96A020a2833d24916b75FDE, "Stelaxis");
        (list[8], names[8]) = (0x4367985A63063fc970b009c6E599e9225181f551, "Goliath");
    }

    //------------------------------------------//
    // a) Titan's state: the block being built  //
    //------------------------------------------//

    /// @dev Recomputes the aggregation in the test from each venue's own `quote` answers and requires
    /// the reference to return the same numbers.
    function test_fork_fresh_readMatchesVenueQuotes() public {
        _applyOverrides(fixture);
        (address[] memory list, string[] memory names) = _venues();

        uint256[] memory mids = new uint256[](VENUE_COUNT);
        uint256[] memory bids = new uint256[](VENUE_COUNT);
        uint256[] memory asks = new uint256[](VENUE_COUNT);
        uint256 quoted;

        // Quotes mutate venue state, so the direct pass runs on a snapshot that is rolled back.
        uint256 snapshot = vm.snapshotState();
        console2.log("venue quotes for 1 WETH at block", block.number);
        for (uint256 i; i < VENUE_COUNT; ++i) {
            (bool ok, uint256 quoteOut, uint256 baseOut, bytes4 err) = _directQuote(list[i]);
            if (!ok) {
                console2.log(string.concat("  ", names[i], quoteOut == 0 ? ": bid reverts " : ": ask reverts "));
                console2.logBytes4(err);
                continue;
            }
            bids[quoted] = quoteOut * 1e18 / BASE_AMOUNT;
            asks[quoted] = (quoteOut * 1e18 + baseOut - 1) / baseOut;
            mids[quoted] = (bids[quoted] + asks[quoted]) / 2;
            console2.log(string.concat("  ", names[i], ": bid, ask (USDC, 6 dec), spread (bps x100)"));
            console2.log("   ", bids[quoted], asks[quoted], (asks[quoted] - bids[quoted]) * 1e6 / mids[quoted]);
            ++quoted;
        }
        vm.revertToState(snapshot);

        PropAmmReference.Reading memory r = ref.read();

        // Independent aggregation.
        uint256 median = _medianOf(mids, quoted);
        uint256 used;
        uint256 bestBid;
        uint256 bestAsk = type(uint256).max;
        uint256[] memory kept = new uint256[](quoted);
        for (uint256 i; i < quoted; ++i) {
            uint256 distance = mids[i] > median ? mids[i] - median : median - mids[i];
            if (distance * 10_000 > median * MAX_DEVIATION_BPS) continue;
            kept[used++] = mids[i];
            if (bids[i] > bestBid) bestBid = bids[i];
            if (asks[i] < bestAsk) bestAsk = asks[i];
            // Every venue used is within the deviation bound of the returned mid as well.
            assertApproxEqRel(mids[i], r.mid, uint256(MAX_DEVIATION_BPS) * 1e14);
        }

        assertEq(r.venuesUsed, used, "venues used");
        assertEq(r.mid, _medianOf(kept, used), "mid");
        assertEq(r.bestBid, bestBid, "best bid");
        assertEq(r.bestAsk, bestAsk, "best ask");
        // What this fixture holds: seven two-sided venues (Fermi and Tempest drop), none an outlier.
        assertEq(quoted, 7, "venues quoted");
        assertEq(r.venuesUsed, 7);
        assertEq(r.mid, 1817050424);

        console2.log("reference: mid, best bid, best ask (USDC, 6 dec)");
        console2.log("   ", r.mid, r.bestBid, r.bestAsk);
        console2.log("venues quoted, used:", quoted, r.venuesUsed);
        if (r.bestAsk >= r.bestBid) {
            console2.log("best spread (bps x100):", (r.bestAsk - r.bestBid) * 1e6 / r.mid);
        } else {
            console2.log("best bid crosses best ask by (bps x100):", (r.bestBid - r.bestAsk) * 1e6 / r.mid);
        }
        _logOtherPrices(r.mid);
    }

    /// @dev Gas of each venue's two-sided quote through the reference, every venue touched for the
    /// first time in the transaction.
    function test_fork_fresh_gasPerVenue() public {
        _applyOverrides(fixture);
        (, string[] memory names) = _venues();

        console2.log("gas of a two-sided quote, per venue (ok, gas)");
        uint256 total;
        for (uint256 i; i < VENUE_COUNT; ++i) {
            uint256 gasBefore = gasleft();
            (bool ok,,) = ref.quoteVenue(i);
            uint256 used = gasBefore - gasleft();
            total += used;
            console2.log(string.concat("  ", names[i]), ok, used);
        }
        console2.log("sum:", total);
    }

    /// @dev Gas of the full read, as the first thing that touches the venues.
    function test_fork_fresh_gasOfRead() public {
        _applyOverrides(fixture);

        uint256 gasBefore = gasleft();
        PropAmmReference.Reading memory r = ref.read();
        uint256 used = gasBefore - gasleft();

        console2.log("read() over 9 venues: gas, venues used, gas per configured venue");
        console2.log("   ", used, r.venuesUsed, used / VENUE_COUNT);
        assertLt(used, 2_500_000);
    }

    /// @dev A reference over the five cheapest venues that answer in this block.
    function test_fork_fresh_cheapSubset() public {
        _applyOverrides(fixture);
        address[] memory subset = new address[](5);
        subset[0] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE; // Stelaxis
        subset[1] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
        subset[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a; // Bebop
        subset[3] = 0x20861433D9119B866EEB398cb1ad46652A3cF953; // TaurusFi
        subset[4] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3; // El Zorro
        PropAmmReference five = _referenceOver(subset);

        uint256 gasBefore = gasleft();
        PropAmmReference.Reading memory r = five.read();
        uint256 used = gasBefore - gasleft();

        uint256 fullMid = ref.read().mid;

        console2.log("read() over 5 venues: gas, venues used, gas per venue, mid");
        console2.log("   ", used, r.venuesUsed, used / 5);
        console2.log("   ", r.mid);
        console2.log("mid over all 9:", fullMid);

        assertEq(r.venuesUsed, 5);
        assertApproxEqRel(r.mid, fullMid, 2e14); // 2 bps
    }

    /// @dev The exact-size quote: which venues answer for 5 and for 20 WETH, the best, and the gas
    /// of the read that returns it together with the mid.
    function test_fork_fresh_exactSizeQuote() public {
        _applyOverrides(fixture);

        uint256 gasBefore = gasleft();
        (bool ok, IPriceReference.Reading memory r, IPriceReference.Quote memory best) =
            ref.tryReadWithQuote(WETH, 5 ether);
        uint256 used = gasBefore - gasleft();
        assertTrue(ok);
        assertEq(r.mid, 1817050424);
        console2.log("tryReadWithQuote(5 WETH) over 9 venues: gas, venues used, venues quoting the size");
        console2.log("   ", used, r.venuesUsed, best.quotes);
        console2.log("best USDC for 5 WETH, venue, 5 WETH at the mid:");
        console2.log("   ", best.amountOut, best.venue, 5 * r.mid);
        assertEq(best.quotes, 7);
        // Within 2 bps of the mid.
        assertApproxEqRel(best.amountOut, 5 * r.mid, 2e14);
        assertLt(best.amountOut, 5 * r.mid);

        (ok, r, best) = ref.tryReadWithQuote(WETH, 20 ether);
        console2.log("20 WETH: venues quoting the size, best, at the mid:");
        console2.log("   ", best.quotes, best.amountOut, 20 * r.mid);
        assertGe(best.quotes, 3);

        (ok, r, best) = ref.tryReadWithQuote(USDC, 9_000e6);
        console2.log("9,000 USDC: venues quoting the size, best WETH, at the mid:");
        console2.log("   ", best.quotes, best.amountOut, uint256(9_000e6) * 1e18 / r.mid);
        assertGe(best.quotes, 3);
    }

    /// @dev The same read over the five cheapest venues.
    function test_fork_fresh_exactSizeQuoteCheapSubset() public {
        _applyOverrides(fixture);
        address[] memory subset = new address[](5);
        subset[0] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE; // Stelaxis
        subset[1] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
        subset[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a; // Bebop
        subset[3] = 0x20861433D9119B866EEB398cb1ad46652A3cF953; // TaurusFi
        subset[4] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3; // El Zorro
        PropAmmReference five = _referenceOver(subset);

        uint256 gasBefore = gasleft();
        (bool ok,, IPriceReference.Quote memory best) = five.tryReadWithQuote(WETH, 5 ether);
        uint256 used = gasBefore - gasleft();
        assertTrue(ok);
        console2.log("tryReadWithQuote(5 WETH) over 5 venues: gas, venues quoting the size", used, best.quotes);
        console2.log("best USDC for 5 WETH, venue:", best.amountOut, best.venue);
    }

    //--------------------------------------------------//
    // b) Stale state: the same block without the makers //
    //--------------------------------------------------//

    /// @dev The target block and time on the parent block's state: what a contract reads when no
    /// maker update landed before it in the block.
    function test_fork_stale_noVenueQuotesAndReadFailsClosed() public {
        _pinBlock(fixture);
        (address[] memory list, string[] memory names) = _venues();

        uint256 snapshot = vm.snapshotState();
        uint256 answering;
        console2.log("stale state, block", block.number);
        for (uint256 i; i < VENUE_COUNT; ++i) {
            (bool ok, uint256 quoteOut, uint256 baseOut, bytes4 err) = _directQuote(list[i]);
            if (ok) {
                ++answering;
                console2.log(string.concat("  ", names[i], ": quotes on stale state (USDC out, WETH back)"));
                console2.log("   ", quoteOut, baseOut);
            } else {
                console2.log(string.concat("  ", names[i], quoteOut == 0 ? ": bid reverts " : ": ask reverts "));
                console2.logBytes4(err);
            }
        }
        vm.revertToState(snapshot);

        assertEq(answering, 0, "a venue quoted on stale state");

        uint256 gasBefore = gasleft();
        (bool refOk, PropAmmReference.Reading memory r) = ref.tryRead();
        console2.log("tryRead() on stale state: gas", gasBefore - gasleft());
        assertFalse(refOk);
        assertEq(r.venuesUsed, 0);

        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.InsufficientVenues.selector, 0, 0, MIN_VENUES));
        ref.read();
    }

    /// @dev Titan's state read one block after the block it was built for.
    function test_fork_fresh_oneBlockLate() public {
        _applyOverrides(fixture);
        vm.roll(fixture.targetBlock + 1);
        vm.warp(fixture.targetTime + 12);
        (address[] memory list, string[] memory names) = _venues();

        uint256 snapshot = vm.snapshotState();
        console2.log("Titan's state one block late, block", block.number);
        for (uint256 i; i < VENUE_COUNT; ++i) {
            (bool ok,,, bytes4 err) = _directQuote(list[i]);
            console2.log(string.concat("  ", names[i], ok ? ": still quotes" : ": reverts"));
            if (!ok) console2.logBytes4(err);
        }
        vm.revertToState(snapshot);

        (bool refOk, PropAmmReference.Reading memory r) = ref.tryRead();
        console2.log("tryRead(): ok, venues used, mid");
        console2.log("   ", refOk, r.venuesUsed, r.mid);

        // Every venue ties its state to the block it was published for: late is the same as absent.
        assertFalse(refOk);
        assertEq(r.venuesUsed, 0);
    }

    //----------//
    // Helpers  //
    //----------//

    /// @dev `ok` only for a two-sided quote. On failure `quoteOut` is zero when the bid call failed
    /// and non-zero when the ask call did; `err` is the revert selector.
    function _directQuote(address venue) internal returns (bool ok, uint256 quoteOut, uint256 baseOut, bytes4 err) {
        try IPropAMM(venue).quote(WETH, USDC, BASE_AMOUNT) returns (uint256 out) {
            quoteOut = out;
        } catch (bytes memory reason) {
            return (false, 0, 0, bytes4(reason));
        }
        try IPropAMM(venue).quote(USDC, WETH, quoteOut) returns (uint256 out) {
            baseOut = out;
        } catch (bytes memory reason) {
            return (false, quoteOut, 0, bytes4(reason));
        }
        ok = quoteOut != 0 && baseOut != 0 && baseOut <= BASE_AMOUNT;
    }

    function _medianOf(uint256[] memory values, uint256 count) internal returns (uint256) {
        uint256[] memory sorted = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            sorted[i] = values[i];
        }
        sorted = vm.sort(sorted);
        if (count % 2 == 1) return sorted[count / 2];
        return (sorted[count / 2 - 1] + sorted[count / 2]) / 2;
    }

    /// @dev Context only: the fork block's Uniswap v3 0.05% pool price and Chainlink's ETH/USD answer.
    function _logOtherPrices(uint256 mid) internal view {
        (uint160 sqrtPriceX96,,,,,,) = IUniswapV3PoolSlot0(UNISWAP_V3_USDC_WETH_005).slot0();
        // The pool is USDC/WETH (token0 USDC): price is WETH raw per USDC raw. Inverted, at 1e18 scale.
        uint256 poolPrice = (uint256(1) << 192) * 1e18 / (uint256(sqrtPriceX96) * uint256(sqrtPriceX96));
        (, int256 answer,, uint256 updatedAt,) = IChainlinkFeed(CHAINLINK_ETH_USD).latestRoundData();
        uint256 chainlink = uint256(answer) / 100; // 8 decimals to 6

        console2.log("Uniswap v3 0.05% pool price, distance from mid (bps x100):");
        console2.log("   ", poolPrice, _distance(poolPrice, mid));
        console2.log("Chainlink ETH/USD, distance from mid (bps x100), age (s):");
        console2.log("   ", chainlink, _distance(chainlink, mid), block.timestamp - updatedAt);
    }

    function _distance(uint256 a, uint256 b) internal pure returns (uint256) {
        return (a > b ? a - b : b - a) * 1e6 / b;
    }
}
