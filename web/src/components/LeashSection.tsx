import { useMemo, useState } from 'react'
import { config } from '../config'
import { fmt, fmtInt, blockTime } from '../lib/format'
import { type VaultState } from '../lib/vault'
import type { ChainEvents } from '../lib/events'
import type { Kline } from '../lib/binance'
import type { Showcase } from '../lib/showcase'
import { reasonInfo } from '../lib/reasons'
import { SectionHead, Reveal } from './ui'
import { RefusalFeed } from './RefusalFeed'

const BLOCK_MS = 12_000

interface Dot {
  x: number
  y: number
  kind: 'exec' | 'refused' | 'illustrative'
  label: string
  detail: string
}

export function LeashSection({ series, events, vault, deployTime, showcase, ready }: { series: Kline[]; events: ChainEvents | null; vault: VaultState | null; deployTime: number; showcase: Showcase | null; ready: boolean }) {
  const [note, setNote] = useState<string>('Select a dot to inspect an intent.')
  const limits = showcase?.limits ?? []

  const chart = useMemo(() => {
    const W = 960, H = 340, L = 58, R = 16, T = 16, B = 32
    const t0 = deployTime || Date.now() - 6 * 3600_000
    const t1 = Date.now()
    const span = Math.max(1, t1 - t0)
    const X = (time: number) => L + ((W - L - R) * (time - t0)) / span
    const blockTimeMs = (bn: bigint) => t0 + Number(bn - config.deployBlock) * BLOCK_MS

    const mids = series.map((k) => k.mid)
    const rangeLo = vault ? vault.rangeLowerPrice : undefined
    const rangeHi = vault ? vault.rangeUpperPrice : undefined
    const all = [...mids]
    if (rangeLo) all.push(rangeLo)
    if (rangeHi) all.push(rangeHi)
    const lo = all.length ? Math.min(...all) : 1690
    const hi = all.length ? Math.max(...all) : 1730
    const pad = (hi - lo) * 0.12 || 6
    const yLo = lo - pad, yHi = hi + pad
    const Y = (p: number) => T + (H - T - B) * (1 - (p - yLo) / (yHi - yLo))

    // grid
    let grid = ''
    for (let g = 0; g <= 4; g++) {
      const v = yLo + ((yHi - yLo) * g) / 4
      const y = Y(v)
      grid += `<line class="svg-grid" x1="${L}" y1="${y.toFixed(1)}" x2="${W - R}" y2="${y.toFixed(1)}"/><text class="svg-txt" x="${L - 8}" y="${(y + 3).toFixed(1)}" text-anchor="end">${fmt(v, 0)}</text>`
    }
    const ticks = 5
    for (let g = 0; g <= ticks; g++) {
      const time = t0 + (span * g) / ticks
      const x = X(time)
      grid += `<text class="svg-txt" x="${x.toFixed(1)}" y="${H - 10}" text-anchor="middle">${blockTime(time / 1000)}</text>`
    }

    // reference band (±0.30% around market mid; illustrative between rebalances)
    let band = ''
    let refLine = ''
    let priceLine = ''
    if (series.length >= 2) {
      const up = series.map((k) => `${X(k.time).toFixed(1)},${Y(k.mid * 1.003).toFixed(1)}`)
      const dn = series.map((k) => `${X(k.time).toFixed(1)},${Y(k.mid * 0.997).toFixed(1)}`).reverse()
      band = `M${up.join(' L')} L${dn.join(' L')} Z`
      refLine = 'M' + series.map((k) => `${X(k.time).toFixed(1)},${Y(k.mid).toFixed(1)}`).join(' L')
      priceLine = refLine
    }

    // vault range (real, from the latest RebalanceDetail)
    let range = ''
    if (vault && events && events.detail.length) {
      const first = events.detail[0]
      const x1 = X(blockTimeMs(first.blockNumber))
      const x2 = X(t1)
      const y1 = Y(vault.rangeUpperPrice)
      const y2 = Y(vault.rangeLowerPrice)
      range = `<rect x="${x1.toFixed(1)}" y="${y1.toFixed(1)}" width="${Math.max(0, x2 - x1).toFixed(1)}" height="${Math.max(0, y2 - y1).toFixed(1)}" fill="var(--lime)" opacity="0.10"/><line x1="${x1.toFixed(1)}" y1="${y1.toFixed(1)}" x2="${x2.toFixed(1)}" y2="${y1.toFixed(1)}" stroke="var(--lime)" opacity="0.5"/><line x1="${x1.toFixed(1)}" y1="${y2.toFixed(1)}" x2="${x2.toFixed(1)}" y2="${y2.toFixed(1)}" stroke="var(--lime)" opacity="0.5"/>`
    }

    const priceAt = (time: number) => {
      if (!series.length) return (yLo + yHi) / 2
      let best = series[0]
      for (const k of series) if (Math.abs(k.time - time) < Math.abs(best.time - time)) best = k
      return best.mid
    }

    const dots: Dot[] = []
    if (events) {
      for (const r of events.rebalanced) {
        const a = r.args as unknown as { refMid: bigint }
        const time = blockTimeMs(r.blockNumber)
        const p = Number(a.refMid) / 1e6
        dots.push({ x: X(time), y: Y(p), kind: 'exec', label: 'executed', detail: `block ${fmtInt(r.blockNumber)} · reference ${fmt(p)} · all limits passed` })
      }
      for (const r of events.refused) {
        const a = r.args as unknown as { reason: number }
        const time = blockTimeMs(r.blockNumber)
        const info = reasonInfo(Number(a.reason))
        dots.push({ x: X(time), y: Y(priceAt(time)), kind: 'refused', label: 'refused — ' + info.name, detail: `block ${fmtInt(r.blockNumber)} · ${info.plain}` })
      }
    }
    // Illustrative refused intents (no on-chain refusals yet) — clearly marked.
    const ill: Array<[number, number]> = [[0.18, 7], [0.34, 8], [0.5, 6], [0.66, 4], [0.82, 1]]
    const hasRealRefused = (events?.refused.length ?? 0) > 0
    if (!hasRealRefused) {
      for (const [f, code] of ill) {
        const time = t0 + span * f
        const info = reasonInfo(code)
        dots.push({ x: X(time), y: Y(priceAt(time)) - 16, kind: 'illustrative', label: 'refused — ' + info.name + ' (illustrative)', detail: `illustrative intent · ${info.plain} · ${info.limit}` })
      }
    }

    return { W, H, grid, band, refLine, priceLine, range, dots, hasSeries: series.length >= 2 }
  }, [series, events, vault, deployTime])

  return (
    <Reveal id="leash" className="card panelpad mt-4">
      <SectionHead num="02" eyebrow="intents · limits" title={<>The limits<span className="c-cyan">.</span></>} badge={<span className="badge">ETH / USDC</span>} />
      <p className="mut text-[13.5px] leading-relaxed max-w-2xl mt-3 mb-5">
        Each intent is a dot: <span className="c-lime mono">green</span> executed, <span className="c-red mono">red</span> refused, with the reason. The amber band is where the hook allows the range’s centre: within 0.30% of the makers’ median.
      </p>

      <div className="grid lg:grid-cols-3 gap-4">
        <div className="lg:col-span-2 subcard p-4 relative">
          <div className="flex flex-wrap items-center justify-between gap-2 mb-3">
            <span className="label">ETH / USDC · vault range vs reference band · since deploy</span>
            <div className="flex gap-3 mono text-[10px] mut flex-wrap">
              <span><span className="c-cyan">—</span> market price</span>
              <span><span className="c-amber">┄</span> reference ±0.30%</span>
              <span><span className="c-lime">▮</span> vault range</span>
              <span><span className="c-lime">●</span> executed</span>
              <span><span className="c-red">◌</span> refused (illustrative)</span>
            </div>
          </div>
          <svg viewBox={`0 0 ${chart.W} ${chart.H}`} className="w-full block" role="img" aria-label="ETH/USDC price with reference band, vault range and intent verdicts">
            <g dangerouslySetInnerHTML={{ __html: chart.grid }} />
            {chart.band && <path d={chart.band} fill="var(--amber)" opacity="0.10" />}
            {chart.range && <g dangerouslySetInnerHTML={{ __html: chart.range }} />}
            {chart.refLine && <path d={chart.refLine} fill="none" stroke="var(--amber)" strokeWidth="1.2" strokeDasharray="5 4" />}
            {chart.priceLine && <path d={chart.priceLine} fill="none" stroke="var(--cyan)" strokeWidth="1.8" />}
            {chart.dots.map((d, i) => (
              <circle key={i} className="intent-dot" cx={d.x} cy={d.y} r={5.5}
                fill={d.kind === 'exec' ? 'var(--lime)' : d.kind === 'refused' ? 'var(--red)' : 'none'}
                stroke={d.kind === 'illustrative' ? 'var(--red)' : 'var(--bg)'}
                strokeWidth={d.kind === 'illustrative' ? 1.8 : 2}
                strokeDasharray={d.kind === 'illustrative' ? '2 2' : undefined}
                tabIndex={0} role="button" aria-label={d.label}
                onClick={() => setNote(d.label + ' — ' + d.detail)}
                onKeyDown={(e) => { if (e.key === 'Enter' || e.key === ' ') setNote(d.label + ' — ' + d.detail) }}>
                <title>{d.label + ' — ' + d.detail}</title>
              </circle>
            ))}
          </svg>
          {!chart.hasSeries && <div className="note mt-1">market series loading — the band and range use live chain data</div>}
          <div className="note mt-2">market price: Binance ETHUSDC (real) · reference band illustrative between rebalances · refused dots illustrative until on-chain refusals exist</div>
          <div className="mono text-[11px] mut mt-2" aria-live="polite">{note}</div>
        </div>

        <div className="grid grid-cols-2 lg:grid-cols-1 gap-3">
          {limits.map((l) => (
            <div key={l.name} className="subcard p-3.5">
              <div className="label mb-1">{l.name}</div>
              <div className="mono font-semibold text-[20px] c-amber">{l.value}</div>
            </div>
          ))}
          {limits.length === 0 && <div className="note">limits loading…</div>}
        </div>
      </div>

      <RefusalFeed events={events} ready={ready} />
    </Reveal>
  )
}
