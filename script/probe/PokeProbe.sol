// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IPropAMM} from "../../src/interfaces/IPropAMM.sol";

/// @title PokeProbe
/// @notice Sells dust WETH to each named maker for USDC, as an ordinary transaction would, and reports
/// which sales filled. A failing maker is undone on its own and skipped. `poke` never reverts on it;
/// `pokeAtLeast` reverts unless enough sales filled, as a swap that needs fresh makers does.
contract PokeProbe {
    using SafeERC20 for IERC20;

    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    /// @dev Gas for one sale, so a maker that burns gas cannot take the transaction's.
    uint256 public constant SALE_GAS = 500_000;
    /// @dev The least USDC accepted per sale (raw units): about $0.05 for 0.00005 WETH.
    uint256 public constant MIN_OUT = 50_000;

    address public immutable owner;

    event Poked(uint256 indexed blockNumber, address indexed maker, bool filled, uint256 usdcOut);

    error NotOwner();
    error OnlySelf();
    error TooFewFills(uint256 filled, uint256 minFilled);

    constructor() {
        owner = msg.sender;
    }

    function poke(address[] calldata makers, uint256 dust) external {
        if (msg.sender != owner) revert NotOwner();
        _poke(makers, dust);
    }

    /// @notice `poke`, and the whole transaction reverts unless at least `minFilled` sales filled.
    function pokeAtLeast(address[] calldata makers, uint256 dust, uint256 minFilled) external {
        if (msg.sender != owner) revert NotOwner();
        uint256 filled = _poke(makers, dust);
        if (filled < minFilled) revert TooFewFills(filled, minFilled);
    }

    function _poke(address[] calldata makers, uint256 dust) internal returns (uint256 filledCount) {
        for (uint256 i; i < makers.length; ++i) {
            uint256 before = IERC20(USDC).balanceOf(address(this));
            bool filled;
            try this.sale{gas: SALE_GAS}(makers[i], dust) {
                filled = true;
            } catch {}
            uint256 out = filled ? IERC20(USDC).balanceOf(address(this)) - before : 0;
            if (filled) ++filledCount;
            emit Poked(block.number, makers[i], filled, out);
        }
    }

    /// @dev Only this contract calls it, so that a failing sale is undone on its own.
    function sale(address maker, uint256 dust) external {
        if (msg.sender != address(this)) revert OnlySelf();
        IERC20(WETH).safeTransfer(maker, dust);
        IPropAMM(maker).swap(WETH, USDC, dust, MIN_OUT, address(this), block.timestamp);
    }

    function sweep(address token) external {
        if (msg.sender != owner) revert NotOwner();
        IERC20(token).safeTransfer(owner, IERC20(token).balanceOf(address(this)));
    }
}
