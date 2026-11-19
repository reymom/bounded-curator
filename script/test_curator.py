"""The curator's policy, with no chain: `python3 -m pytest script/test_curator.py` or run directly."""
import math
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from curator import inventory_swap, new_range, should_move, snap, tick_of  # noqa: E402

# USDC (6 decimals) is currency0 and WETH (18) currency1, as on mainnet: the raw price is WETH units per
# USDC unit, 1e12 / (USDC per ETH).
PRICE = 1e12 / 1800


def amounts_for(liquidity, price, lower, upper):
    s, a, b = math.sqrt(price), 1.0001 ** (lower / 2), 1.0001 ** (upper / 2)
    return liquidity * (1 / s - 1 / b), liquidity * (s - a)


def test_tick_matches_uniswap():
    # 1,800 USDC per WETH; the mainnet deployment logged tick 201,330 at about 1,806.
    assert tick_of(PRICE) == 201_364
    assert snap(201_364, 10) == 201_360
    assert snap(-15, 10) == -20


def test_should_move():
    assert should_move(1_000, 400, 1_600, 1_000, 0.5, 100) is None
    assert should_move(1_400, 400, 1_600, 1_400, 0.5, 1_000).startswith("pool tick")
    assert should_move(1_700, 400, 1_600, 1_700, 0.5, 1_000) == "pool out of range"
    assert should_move(1_000, 400, 1_600, 1_150, 0.5, 100).startswith("range centre")


def test_new_range_is_centred_and_spaced():
    lower, upper = new_range(201_364, 600, 10)
    assert (lower, upper) == (200_760, 201_960)
    assert lower % 10 == 0 and upper % 10 == 0
    assert abs((lower + upper) / 2 - 201_364) <= 5


def test_inventory_swap_reaches_the_ratio():
    lower, upper = new_range(tick_of(PRICE), 600, 10)
    want0, want1 = amounts_for(1e15, PRICE, lower, upper)
    # Too much USDC: sell currency0, and what is left holds the range's ratio within the margin.
    h0, h1 = want0 * 1.5, want1 * 0.5
    zero_for_one, amount = inventory_swap(h0, h1, PRICE, lower, upper, margin=0)
    assert zero_for_one
    r0, r1 = h0 - amount, h1 + amount * PRICE
    assert math.isclose(r1 / r0, want1 / want0, rel_tol=1e-6)
    # Too much WETH: the other way.
    zero_for_one, amount = inventory_swap(want0 * 0.5, want1 * 1.5, PRICE, lower, upper, margin=0)
    assert not zero_for_one
    r0, r1 = want0 * 0.5 + amount / PRICE, want1 * 1.5 - amount
    assert math.isclose(r1 / r0, want1 / want0, rel_tol=1e-6)
    # Already at the ratio: nothing to swap.
    _, amount = inventory_swap(want0, want1, PRICE, lower, upper, margin=0)
    assert amount < want1 * 1e-6


def test_margin_keeps_the_swap_short():
    lower, upper = new_range(tick_of(PRICE), 600, 10)
    want0, want1 = amounts_for(1e15, PRICE, lower, upper)
    _, exact = inventory_swap(want0 * 2, want1, PRICE, lower, upper, margin=0)
    _, short = inventory_swap(want0 * 2, want1, PRICE, lower, upper)
    assert short < exact and short >= exact * 0.97


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_"):
            fn()
            print("ok", name)
