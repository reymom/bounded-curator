// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPropAMM} from "../../src/interfaces/IPropAMM.sol";
import {MockToken} from "./MockToken.sol";

/// @notice A venue that quotes fixed bid and ask prices (quote raw units per base raw unit, 1e18 scale)
/// and can be switched into the ways a real venue misbehaves.
contract MockVenue is IPropAMM {
    enum Mode {
        Honest,
        Revert,
        RevertAskOnly,
        ReturnZero,
        ReturnMax,
        ReturnNothing,
        ReturnBomb,
        BurnGas,
        Steal,
        RevertAboveSize
    }

    address public immutable base;
    uint256 public bid;
    uint256 public ask;
    Mode public mode;
    uint256 public calls;

    error Inactive();

    constructor(address base_, uint256 bid_, uint256 ask_) {
        base = base_;
        bid = bid_;
        ask = ask_;
    }

    function setPrices(uint256 bid_, uint256 ask_) external {
        bid = bid_;
        ask = ask_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function quote(address tokenIn, address, uint256 amountIn) external returns (uint256 amountOut) {
        ++calls;
        if (reenterOnQuote && reenterTarget != address(0)) {
            (, reenterResult) = reenterTarget.call(reenterData);
        }
        Mode m = mode;
        bool selling = tokenIn == base;

        if (m == Mode.Revert || (m == Mode.RevertAskOnly && !selling)) revert Inactive();
        if (m == Mode.ReturnZero) return 0;
        if (m == Mode.ReturnMax) return type(uint256).max;
        if (m == Mode.ReturnNothing) {
            assembly {
                return(0, 0)
            }
        }
        if (m == Mode.ReturnBomb) {
            // 64 kB of return data, for a caller that would copy it.
            assembly {
                return(0, 0x10000)
            }
        }
        if (m == Mode.BurnGas) {
            while (true) {
                ++calls;
            }
        }
        if (m == Mode.Steal) MockToken(tokenIn).take(msg.sender, 1);

        if (mode == Mode.RevertAboveSize && amountIn > sizeLimit) revert Inactive();
        amountOut = selling ? amountIn * bid / 1e18 : amountIn * 1e18 / ask;
        // A different price for one exact size, in basis points of the normal answer.
        if (amountIn == skewedSize) amountOut = amountOut * skewBps / 10_000;
    }

    uint256 public sizeLimit;
    uint256 public skewedSize;
    uint256 public skewBps;

    function setSizeLimit(uint256 sizeLimit_) external {
        mode = Mode.RevertAboveSize;
        sizeLimit = sizeLimit_;
    }

    function setSizeSkew(uint256 size, uint256 bps) external {
        skewedSize = size;
        skewBps = bps;
    }

    /// @notice Share of the quoted amount a swap actually delivers, in basis points.
    uint256 public deliverBps = 10_000;
    bool public swapReverts;
    address public reenterTarget;
    bytes public reenterData;
    bytes public reenterResult;

    function setDeliverBps(uint256 deliverBps_) external {
        deliverBps = deliverBps_;
    }

    function setSwapReverts(bool swapReverts_) external {
        swapReverts = swapReverts_;
    }

    /// @notice Whether a swap delivers exactly the caller's `minAmountOut`, whatever it quoted: the
    /// most a venue can keep from a vault that holds it to that floor.
    bool public payFloor;

    function setPayFloor(bool payFloor_) external {
        payFloor = payFloor_;
    }

    /// @dev During the next swaps, call `target` with `data` and keep what comes back.
    function setReentry(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    bool public reenterOnQuote;

    /// @dev Make that call during quotes as well.
    function setReenterOnQuote(bool reenterOnQuote_) external {
        reenterOnQuote = reenterOnQuote_;
    }

    /// @dev Pays from its own balance of `tokenOut`. Reports the full quote whatever it delivers,
    /// and ignores `minAmountOut` unless told to pay exactly that: a venue that under-delivers does
    /// not police itself.
    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut, address recipient, uint256)
        external
        returns (uint256 amountOut)
    {
        if (swapReverts) revert Inactive();
        if (reenterTarget != address(0)) {
            (, reenterResult) = reenterTarget.call(reenterData);
        }
        amountOut = tokenIn == base ? amountIn * bid / 1e18 : amountIn * 1e18 / ask;
        MockToken(tokenOut).transfer(recipient, payFloor ? minAmountOut : amountOut * deliverBps / 10_000);
    }
}
