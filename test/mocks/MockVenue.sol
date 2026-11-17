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
        Steal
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

        amountOut = selling ? amountIn * bid / 1e18 : amountIn * 1e18 / ask;
    }
}
