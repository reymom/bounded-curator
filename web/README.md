# Site

The Bounded Curator website: a static Vite + React + TypeScript + Tailwind + viem build with three pages and no
backend. What is live is read in the browser from public Ethereum RPCs and from Titan's public data endpoint.

- Home (`#/`): the replay of mainnet block 26,502,249, and live quotes of the makers against Uniswap's best pool at
  three sizes, after gas.
- Results (`#/results`): every mainnet transaction, the fork scorecard and the price by swap size.
- Swap (`#/swap`): quotes any size against Uniswap, plain and with the state Titan publishes for the block it is
  building, and sends the swap from an injected wallet through Uniswap's Universal Router. `?hook=0x...` in the
  address points it at another hook.

```sh
npm install
npm run dev      # local server
npm run build    # type check and static build to dist/
```

The measured data the pages show is written to `public/data/` by the scripts in `scripts/` (run with `npx tsx`):

| File | Script | What it holds |
|---|---|---|
| `block_26502249.json` | `build-block.ts` | the block's transactions, the swap's receipt and the parent-block quotes of Uniswap's pools |
| `scorecard.json` | `build-results.ts` | the fork scorecard, from `../test/fixtures/scorecard/rows.jsonl` |
| `curves.json` | `build-curves.ts` | quotes at twelve sizes, the makers under Titan's state and Uniswap's pools on the parent block |
| `live_snapshot.json` | `build-snapshot.ts` | one live round, shown and labelled when the live reads fail |

`scripts/check-encode.ts` and `scripts/check-quote.ts` check the swap encoding and the quote against mainnet.
