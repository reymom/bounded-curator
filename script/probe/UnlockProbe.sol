// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IPriceReference} from "../../src/interfaces/IPriceReference.sol";
import {MakerWake} from "../../src/periphery/MakerWake.sol";

/// @title UnlockProbe
/// @notice Does a maker's quote update land when the trade with that maker is made inside
/// `PoolManager.unlock`, as it is from a v4 hook's `beforeSwap`?
/// @dev `probe` unlocks the PoolManager. In the callback the contract sells `dust` WETH, which it
/// holds, to each of the seven makers the keeper's wake names, then reads the price reference the
/// deployed vault uses and emits what happened. The contract opens no PoolManager delta, and the
/// callback cannot revert on the reference not forming, so one included transaction answers the
/// question. The owner takes the leftover tokens back with `sweep`.
contract UnlockProbe is IUnlockCallback, MakerWake {
    using SafeERC20 for IERC20;

    IPoolManager public constant POOL_MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    IPriceReference public immutable priceReference;
    address public immutable owner;

    /// @param wokenMask Bit i is set when the sale to `makers()[i]` filled.
    /// @param formed Whether the reference formed.
    /// @param mid The reference's mid, USDC raw units per WETH raw unit scaled by 1e18; zero when it did not form.
    /// @param venuesUsed How many venues the reference counted.
    /// @param gasUsedInCallback Gas the callback used.
    event UnlockProbed(
        uint256 indexed blockNumber,
        uint256 wokenMask,
        bool formed,
        uint256 mid,
        uint256 venuesUsed,
        uint256 gasUsedInCallback
    );

    error NotOwner();
    error NotPoolManager();

    constructor(IPriceReference priceReference_) {
        priceReference = priceReference_;
        owner = msg.sender;
    }

    /// @notice The makers sold to: Stelaxis, Goliath, Bebop, El Zorro, Metric, Kipseli, Tempest.
    function makers() public pure returns (address[7] memory m) {
        m[0] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE;
        m[1] = 0x4367985A63063fc970b009c6E599e9225181f551;
        m[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a;
        m[3] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3;
        m[4] = 0x99Ab7c1C5eab47801F7937075998527a550fbA8a;
        m[5] = 0x71e790dd841c8A9061487cb3E78C288E75cE0B3d;
        m[6] = 0x00000003f1ec2379e79F58E12EC6C4F51Ee92149;
    }

    /// @notice Sells `dust` WETH to each maker inside the PoolManager's lock, then reads the reference.
    /// @param dust What each maker is sold.
    /// @param minAmountOut The least USDC accepted from each maker for `dust`.
    function probe(uint256 dust, uint256 minAmountOut) external {
        if (msg.sender != owner) revert NotOwner();
        POOL_MANAGER.unlock(abi.encode(dust, minAmountOut));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        uint256 gasStart = gasleft();
        (uint256 dust, uint256 minAmountOut) = abi.decode(data, (uint256, uint256));

        address[7] memory list = makers();
        uint256 wokenMask;
        for (uint256 i; i < 7; ++i) {
            // The sale is paid from this contract's balance; a failing maker is undone and skipped.
            try this.sellToVenue{gas: WAKE_GAS}(address(this), list[i], WETH, USDC, dust, minAmountOut) {
                wokenMask |= 1 << i;
            } catch {}
        }

        bool formed;
        uint256 mid;
        uint256 venuesUsed;
        try priceReference.tryRead() returns (bool ok, IPriceReference.Reading memory reading) {
            formed = ok;
            venuesUsed = reading.venuesUsed;
            if (ok) mid = reading.mid;
        } catch {}

        emit UnlockProbed(block.number, wokenMask, formed, mid, venuesUsed, gasStart - gasleft());
        return "";
    }

    /// @notice Sends this contract's whole balance of `token` to the owner.
    function sweep(address token) external {
        if (msg.sender != owner) revert NotOwner();
        IERC20(token).safeTransfer(owner, IERC20(token).balanceOf(address(this)));
    }
}
