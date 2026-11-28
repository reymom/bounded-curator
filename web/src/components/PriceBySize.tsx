import { useEffect, useState } from 'react'
import { fmt, money } from '../lib/format'
import { curvesRound, loadCurves, LINE_HOOK, LINE_V3_LOW, LINE_V4, MAKER_ADDRESSES, type Curves } from '../lib/curves'
import { Source } from './ui'

type Dir = 'usdc' | 'weth'
const DIR_LABEL: Record<Dir, string> = { usdc: 'USDC in, WETH out', weth: 'WETH in, USDC out' }
const MAKERS = Object.keys(MAKER_ADDRESSES)
const sgn = (v: number, d = 1) => (v >= 0 ? '+' : '−') + fmt(Math.abs(v), d)
const tone = (v: number | null) => (v === null ? 'mut' : v >= 0 ? 'c-lime' : 'c-red')

function useNarrow(): boolean {
  const [n, setN] = useState(() => window.matchMedia('(max-width: 719px)').matches)
  useEffect(() => {
    const m = window.matchMedia('(max-width: 719px)')
    const on = () => setN(m.matches)
    m.addEventListener('change', on)
    return () => m.removeEventListener('change', on)
  }, [])
  return n
}

const STYLE: Record<string, { color: string; w: number }> = {
  [LINE_HOOK]: { color: 'var(--lime)', w: 2.6 },
  [LINE_V3_LOW]: { color: 'var(--cyan)', w: 1.6 },
  [LINE_V4]: { color: 'var(--amber)', w: 1.6 },
}

function Chart({ c, dir, narrow }: { c: Curves; dir: Dir; narrow: boolean }) {
  const W = narrow ? 340 : 640, H = narrow ? 250 : 280
  const padL = narrow ? 34 : 40, padR = 10, padT = 10, padB = 24
  const d = c.dirs[dir]
  const finite = (names: string[]) => names.flatMap((n) => d.lines[n]).filter((v): v is number => v !== null)
  const vals = finite([LINE_HOOK, LINE_V3_LOW, LINE_V4, ...MAKERS])
  const hi = Math.max(5, Math.ceil(Math.max(...vals) / 5) * 5)
  const lo = Math.max(-30, Math.floor(Math.min(0, ...vals) / 10) * 10)
  const step = hi - lo > 60 ? 20 : hi - lo > 30 ? 10 : 5
  const yt: number[] = []
  for (let t = Math.ceil(lo / step) * step; t <= hi; t += step) yt.push(t)
  const x0 = Math.log10(c.sizes[0]), x1 = Math.log10(c.sizes[c.sizes.length - 1])
  const x = (usd: number) => padL + ((Math.log10(usd) - x0) / (x1 - x0)) * (W - padL - padR)
  const y = (b: number) => padT + ((hi - b) / (hi - lo)) * (H - padT - padB)
  const xt = [100, 1000, 10000, 100000].filter((t) => t >= c.sizes[0] && t <= c.sizes[c.sizes.length - 1])
  const label = (t: number) => '$' + (t >= 1000 ? t / 1000 + 'k' : t)
  const path = (v: Array<number | null>): string => {
    let s = '', pen = false
    v.forEach((b, i) => {
      if (b === null) { pen = false; return }
      s += (pen ? 'L' : 'M') + x(c.sizes[i]).toFixed(1) + ',' + y(b).toFixed(1)
      pen = true
    })
    return s
  }
  const id = 'pbs-clip-' + dir
  return (
    <svg viewBox={`0 0 ${W} ${H}`} className="w-full h-auto block mx-auto max-w-[720px]" role="img"
      aria-label={`${DIR_LABEL[dir]}: the output of the hook, Uniswap v3 0.01% and Uniswap v4 hookless against Uniswap v3 0.05% at sizes from $100 to $100,000`}>
      <defs><clipPath id={id}><rect x={padL} y={padT} width={W - padL - padR} height={H - padT - padB} /></clipPath></defs>
      {yt.map((t) => <line key={t} x1={padL} x2={W - padR} y1={y(t)} y2={y(t)} className="svg-grid" />)}
      {xt.map((t) => <line key={t} x1={x(t)} x2={x(t)} y1={padT} y2={H - padB} className="svg-grid" />)}
      <line x1={padL} x2={W - padR} y1={y(0)} y2={y(0)} stroke="var(--ink)" strokeWidth="1.4" />
      {yt.map((t) => <text key={t} x={padL - 5} y={y(t) + 3.5} textAnchor="end" className="svg-txt">{t}</text>)}
      {xt.map((t) => <text key={t} x={x(t)} y={H - 7} textAnchor={t === xt[xt.length - 1] ? 'end' : 'middle'} className="svg-txt">{label(t)}</text>)}
      <g clipPath={`url(#${id})`} fill="none" strokeLinejoin="round" strokeLinecap="round">
        {MAKERS.map((m) => <path key={m} d={path(d.lines[m])} stroke="var(--violet)" strokeWidth="1" opacity="0.5" />)}
        {[LINE_V3_LOW, LINE_V4, LINE_HOOK].map((n) => <path key={n} d={path(d.lines[n])} stroke={STYLE[n].color} strokeWidth={STYLE[n].w} />)}
      </g>
      {[LINE_V3_LOW, LINE_V4, LINE_HOOK].map((n) => d.lines[n].map((b, i) => b === null || b < lo ? null : <circle key={n + i} cx={x(c.sizes[i])} cy={y(b)} r={n === LINE_HOOK ? 2.6 : 2} fill={STYLE[n].color} />))}
    </svg>
  )
}

const ROWS: Array<[string, string]> = [[LINE_HOOK, 'Hook, maker path'], [LINE_V3_LOW, 'Uniswap v3 0.01%'], [LINE_V4, 'Uniswap v4 hookless'], ...MAKERS.map((m): [string, string] => [m, m])]
const TABLE_SIZES = [1000, 10000, 50000]

export function PriceBySize() {
  const [snap, setSnap] = useState<Curves | null>(null)
  const [live, setLive] = useState<Curves | null>(null)
  const [busy, setBusy] = useState(false)
  const [dir, setDir] = useState<Dir>('weth')
  const narrow = useNarrow()
  useEffect(() => { loadCurves().then((s) => setSnap(s)) }, [])
  const c = live ?? snap

  const refresh = async () => {
    if (busy) return
    setBusy(true)
    try { setLive(await curvesRound()) } catch (e) { console.debug('curves refresh failed', (e as Error).message) }
    setBusy(false)
  }

  return (
    <div>
      <div className="flex items-baseline justify-between gap-3 flex-wrap">
        <h3 className="font-bold text-[22px] tracking-tight">Price by size</h3>
        <span className="chip chip-amber">simulated with Titan’s state</span>
      </div>
      <div className="card panelpad mt-3">
        {!c ? <div className="min-h-[300px]" /> : (
          <>
            <div className="flex items-center justify-between gap-3 flex-wrap mb-1">
              <div className="flex gap-2 flex-wrap">
                {(['weth', 'usdc'] as const).map((k) => (
                  <button key={k} type="button" className={'preset ' + (dir === k ? 'on' : '')} aria-pressed={dir === k} onClick={() => setDir(k)}>{DIR_LABEL[k]}</button>
                ))}
              </div>
              <div className="flex items-center gap-3">
                <Source live={live !== null} block={c.block} />
                <button type="button" className="preset" disabled={busy} onClick={refresh}>Refresh</button>
              </div>
            </div>
            <div className="note mb-2">
              Basis points against Uniswap v3 0.05% at the same size, before gas. That pool is the zero line, so a line above it pays more. The makers and the hook are quoted under the state
              Titan expects for block {c.target.toLocaleString('en-US')}; Uniswap’s pools are quoted on block {c.block.toLocaleString('en-US')} as they are. The thin lines are the five makers on their own. Lines
              leave the chart below -30 bps and stop where a venue does not quote the size.
            </div>
            <Chart c={c} dir={dir} narrow={narrow} />
            <div className="flex flex-wrap gap-x-4 gap-y-1 mt-2 note">
              <span><i className="inline-block w-3 h-[3px] align-middle mr-1" style={{ background: 'var(--lime)' }} />Hook</span>
              <span><i className="inline-block w-3 h-[2px] align-middle mr-1" style={{ background: 'var(--cyan)' }} />Uniswap v3 0.01%</span>
              <span><i className="inline-block w-3 h-[2px] align-middle mr-1" style={{ background: 'var(--amber)' }} />Uniswap v4 hookless</span>
              <span><i className="inline-block w-3 h-[1px] align-middle mr-1" style={{ background: 'var(--violet)' }} />each maker alone</span>
            </div>
            <div className="overflow-x-auto mt-3">
              <table className="w-full text-[12px] min-w-[300px]" style={{ borderCollapse: 'collapse' }}>
                <thead>
                  <tr className="label text-left">
                    <th className="py-2 pr-3 font-medium">{DIR_LABEL[dir]}</th>
                    {TABLE_SIZES.map((s) => <th key={s} className="py-2 pl-2 font-medium text-right">{money(s, 0)}</th>)}
                  </tr>
                </thead>
                <tbody>
                  {ROWS.map(([key, name]) => (
                    <tr key={key} className="border-t border-line">
                      <td className="py-1.5 pr-3 whitespace-nowrap">{name}</td>
                      {TABLE_SIZES.map((s) => {
                        const v = c.dirs[dir].lines[key][c.sizes.indexOf(s)] ?? null
                        return <td key={s} className={'py-1.5 pl-2 text-right mono ' + tone(v)}>{v === null ? 'no quote' : sgn(v)}</td>
                      })}
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </>
        )}
      </div>
    </div>
  )
}
