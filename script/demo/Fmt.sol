// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Numbers as text for the demo's output: thousands separators, fixed decimals, padding.
library Fmt {
    /// @dev `value` has `decimals` decimals; the text keeps `shown` of them, rounded down.
    function fixedPoint(uint256 value, uint256 decimals, uint256 shown) internal pure returns (string memory) {
        uint256 unit = 10 ** decimals;
        uint256 fraction = (value % unit) / 10 ** (decimals - shown);
        if (shown == 0) return grouped(value / unit);
        return string.concat(grouped(value / unit), ".", zeroPadded(fraction, shown));
    }

    /// @dev USDC, 6 decimals, to the cent.
    function usdc(uint256 value) internal pure returns (string memory) {
        return fixedPoint(value, 6, 2);
    }

    /// @dev WETH, 18 decimals, four shown.
    function weth(uint256 value) internal pure returns (string memory) {
        return fixedPoint(value, 18, 4);
    }

    /// @dev A price in USDC per WETH with 6 decimals, four shown.
    function price(uint256 value) internal pure returns (string memory) {
        return fixedPoint(value, 6, 4);
    }

    /// @dev `value` against `base` in basis points with two decimals and a sign.
    function bpsFrom(uint256 value, uint256 base) internal pure returns (string memory) {
        bool negative = value < base;
        uint256 hundredths = (negative ? base - value : value - base) * 1e6 / base;
        return string.concat(negative ? "-" : "+", fixedPoint(hundredths, 2, 2));
    }

    /// @dev The distance between two values in basis points with two decimals, unsigned.
    function gapBps(uint256 a, uint256 b) internal pure returns (string memory) {
        return fixedPoint((a > b ? a - b : b - a) * 1e6 / b, 2, 2);
    }

    function grouped(uint256 value) internal pure returns (string memory text) {
        text = zeroPadded(value % 1000, value < 1000 ? 1 : 3);
        for (value /= 1000; value != 0; value /= 1000) {
            text = string.concat(zeroPadded(value % 1000, value < 1000 ? 1 : 3), ",", text);
        }
    }

    function zeroPadded(uint256 value, uint256 width) internal pure returns (string memory text) {
        bytes memory digits = new bytes(78);
        uint256 length;
        do {
            digits[77 - length++] = bytes1(uint8(48 + value % 10));
            value /= 10;
        } while (value != 0);
        bytes memory out = new bytes(length > width ? length : width);
        for (uint256 i; i < out.length; ++i) {
            out[out.length - 1 - i] = i < length ? digits[77 - i] : bytes1("0");
        }
        return string(out);
    }

    function integer(int256 value) internal pure returns (string memory) {
        return value < 0 ? string.concat("-", zeroPadded(uint256(-value), 1)) : zeroPadded(uint256(value), 1);
    }

    /// @dev `text` followed by spaces up to `width`.
    function left(string memory text, uint256 width) internal pure returns (string memory) {
        return string.concat(text, spaces(text, width));
    }

    /// @dev `text` preceded by spaces up to `width`.
    function right(string memory text, uint256 width) internal pure returns (string memory) {
        return string.concat(spaces(text, width), text);
    }

    function spaces(string memory text, uint256 width) private pure returns (string memory) {
        uint256 length = bytes(text).length;
        bytes memory pad = new bytes(width > length ? width - length : 0);
        for (uint256 i; i < pad.length; ++i) {
            pad[i] = " ";
        }
        return string(pad);
    }
}
