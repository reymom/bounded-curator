# Site

The Bounded Curator website. A static Vite + React + TypeScript + Tailwind + viem build. It reads the
vault's state, its events and the pool's swaps from a public Ethereum RPC, and market prices from
Binance, in the browser. There is no backend.

```sh
npm install
npm run dev      # local server
npm run build    # type check and static build to dist/
```

Measured facts that cannot be read live (the first rebalance's block, the probes, the 29 October
replay, the main pool's LP result) are in `public/data/showcase.json`, each with the way it was
measured.
