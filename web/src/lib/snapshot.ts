import type { LiveRound } from './liveQuote'

// What the live widgets show, in plain numbers. A live round and the committed snapshot have the same shape.
export type SnapRow = {
  dir: 'usdc' | 'weth'
  usd: number
  alt: string | null // Uniswap's best pool
  uniswap: number | null // its output, in tokens (WETH for usdc in, USDC for weth in)
  makers: number | null // the makers' path, same unit
  bps: number | null // before gas
  diffUsd: number | null
  afterUsd: number | null
  afterBps: number | null
  gate: boolean
}
export type Snapshot = {
  block: number
  at: number // ms since epoch
  target: number | null
  makers: string[]
  baseFeeGwei: number
  ethUsd: number
  extraGasUsd: number
  rows: SnapRow[]
}

export function toSnapshot(r: LiveRound): Snapshot {
  return {
    block: Number(r.head),
    at: r.at,
    target: r.target === null ? null : Number(r.target),
    makers: r.makerNames,
    baseFeeGwei: Number(r.baseFee) / 1e9,
    ethUsd: r.ethUsd,
    extraGasUsd: r.rows[0]?.extraGasUsd ?? 0,
    rows: r.rows.map((w) => {
      const scale = w.dir === 'usdc' ? 1e18 : 1e6
      return {
        dir: w.dir, usd: w.usd,
        alt: w.best?.name ?? null,
        uniswap: w.best?.out == null ? null : Number(w.best.out) / scale,
        makers: w.makers === null ? null : Number(w.makers) / scale,
        bps: w.bps, diffUsd: w.diffUsd, afterUsd: w.afterUsd, afterBps: w.afterBps, gate: w.gate,
      }
    }),
  }
}

let cached: Promise<Snapshot | null> | null = null
// The committed snapshot, written by scripts/build-snapshot.ts.
export function loadSnapshot(): Promise<Snapshot | null> {
  cached ??= fetch('./data/live_snapshot.json')
    .then((r) => (r.ok ? (r.json() as Promise<Snapshot>) : null))
    .catch(() => null)
  return cached
}
