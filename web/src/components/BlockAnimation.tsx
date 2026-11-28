import { useEffect, useMemo, useRef, useState } from 'react'
import { config } from '../config'
import { fmt, fmtInt } from '../lib/format'

type Tx = { index: number; hash: string; from: string; to: string | null; kind: 'other' | 'update' | 'swap'; maker?: string }
type BlockData = {
  block: { number: number; builder: string; txCount: number }
  swap: {
    hash: string; index: number; tokenIn: string; tokenOut: string; amountIn: number; amountOut: number; updates: number[]
    dust: Array<{ maker: string; amountIn: number }>
    fill: { maker: string; amountIn: number }
  }
  uniswap: { best: string; out: number }
  bps: number
  txs: Tx[]
}

// Timeline, in seconds. The whole loop is TOTAL long.
const T = { fillEnd: 2.6, swapIn: 2.9, dust0: 3.8, dustStep: 0.4, dustTravel: 0.5, upd0: 6.4, updStep: 0.55, updTravel: 0.6, land: 9.4, fillLine: 9.5, result: 10.4, resultEnd: 12.2, hold: 14.2, total: 15.2 }
const ease = (x: number) => { const c = Math.max(0, Math.min(1, x)); return 1 - Math.pow(1 - c, 3) }
const short = (h: string) => h.slice(0, 6) + '…' + h.slice(-4)

type Pt = { x: number; y: number }
type Layout = {
  W: number; H: number; cols: number; pitch: number; rowPitch: number; cw: number; ch: number; gx: number; gy: number; band: number
  swapSt: { x: number; y: number; w: number; h: number }; hookSt: { x: number; y: number; w: number; h: number }
  pill: (i: number) => { x: number; y: number; w: number; h: number }; font: number
}
const WIDE: Layout = {
  W: 1000, H: 244, cols: 27, pitch: 37, rowPitch: 16, cw: 26, ch: 12, gx: 11, gy: 112, band: 28,
  swapSt: { x: 10, y: 34, w: 215, h: 46 }, hookSt: { x: 270, y: 34, w: 130, h: 46 },
  pill: (i) => ({ x: 450 + i * 110, y: 16, w: 100, h: 26 }), font: 12,
}
const NARROW: Layout = {
  W: 400, H: 300, cols: 18, pitch: 21.2, rowPitch: 15, cw: 17, ch: 10, gx: 9, gy: 150, band: 26,
  swapSt: { x: 8, y: 34, w: 118, h: 36 }, hookSt: { x: 150, y: 34, w: 118, h: 36 },
  pill: (i) => ({ x: 8 + i * 77.5, y: 88, w: 70, h: 22 }), font: 10,
}
const lerp = (a: Pt, b: Pt, p: number): Pt => ({ x: a.x + (b.x - a.x) * p, y: a.y + (b.y - a.y) * p })
const bez = (a: Pt, c1: Pt, c2: Pt, b: Pt, p: number): Pt => {
  const u = 1 - p
  return { x: u * u * u * a.x + 3 * u * u * p * c1.x + 3 * u * p * p * c2.x + p * p * p * b.x, y: u * u * u * a.y + 3 * u * u * p * c1.y + 3 * u * p * p * c2.y + p * p * p * b.y }
}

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

function useReducedMotion(): boolean {
  const [r, setR] = useState(() => window.matchMedia('(prefers-reduced-motion: reduce)').matches)
  useEffect(() => {
    const m = window.matchMedia('(prefers-reduced-motion: reduce)')
    const on = () => setR(m.matches)
    m.addEventListener('change', on)
    return () => m.removeEventListener('change', on)
  }, [])
  return r
}

export function BlockAnimation() {
  const [data, setData] = useState<BlockData | null>(null)
  const reduced = useReducedMotion()
  const narrow = useNarrow()
  const [t, setT] = useState(0)
  const [run, setRun] = useState(0) // bumped by the replay button
  const box = useRef<HTMLDivElement>(null)
  const visible = useRef(true)

  useEffect(() => {
    let off = false
    fetch('./data/block_26502249.json').then((r) => (r.ok ? r.json() : null)).then((j) => { if (!off && j) setData(j) }).catch((e) => console.debug('block data', e))
    return () => { off = true }
  }, [])

  useEffect(() => {
    const el = box.current
    if (!el) return
    const io = new IntersectionObserver(([e]) => { visible.current = e.isIntersecting })
    io.observe(el)
    return () => io.disconnect()
  }, [data])

  useEffect(() => {
    if (!data) return
    if (reduced) { setT(T.hold); return }
    let raf = 0
    let start = performance.now()
    let last = start
    let prev = 0
    const tick = (now: number) => {
      raf = requestAnimationFrame(tick)
      if (!visible.current || document.hidden) { start += now - last; last = now; return } // paused: the clock stands still
      last = now
      if (now - prev < 30) return
      prev = now
      let el = (now - start) / 1000
      if (el >= T.total) { start = now; el = 0 }
      setT(el)
    }
    raf = requestAnimationFrame(tick)
    return () => cancelAnimationFrame(raf)
  }, [data, reduced, run])

  const model = useMemo(() => {
    if (!data) return null
    const special = new Set<number>([...data.swap.updates, data.swap.index])
    const others = data.txs.filter((x) => !special.has(x.index)).map((x) => x.index)
    return { special, others, rank: new Map<number, number>(others.map((idx, i) => [idx, i])) }
  }, [data])

  if (!data || !model) return <div className="card panelpad min-h-[420px]" aria-hidden="true" />

  const L = narrow ? NARROW : WIDE
  const { swap } = data
  const nUpd = swap.updates.length
  const makers = swap.dust.map((d) => d.maker)
  const makerOfUpdate = (idx: number): string => data.txs[idx].maker ?? short(data.txs[idx].from)
  const cellPos = (idx: number): Pt => {
    const row = Math.floor(idx / L.cols), col = idx % L.cols
    return { x: L.gx + col * L.pitch, y: L.gy + row * L.rowPitch + (row > 0 ? L.band : 0) }
  }
  const pillBox = (i: number) => L.pill(i)
  const pillBottom = (i: number): Pt => { const p = pillBox(i); return { x: p.x + p.w / 2, y: p.y + p.h } }
  const pillTop = (i: number): Pt => { const p = pillBox(i); return { x: p.x + p.w / 2, y: p.y } }
  const hookOut: Pt = narrow ? { x: L.hookSt.x + L.hookSt.w / 2, y: L.hookSt.y + L.hookSt.h } : { x: L.hookSt.x + L.hookSt.w, y: L.hookSt.y + L.hookSt.h / 2 }
  const swapOut: Pt = { x: L.swapSt.x + L.swapSt.w, y: L.swapSt.y + L.swapSt.h / 2 }
  const hookIn: Pt = { x: L.hookSt.x, y: L.hookSt.y + L.hookSt.h / 2 }
  const swapTop: Pt = { x: L.swapSt.x + L.swapSt.w / 2, y: L.swapSt.y }

  const prog = (t0: number, dur: number) => Math.max(0, Math.min(1, (t - t0) / dur))
  const filled = Math.floor(ease(t / T.fillEnd) * model.others.length)
  const landed = t >= T.land
  const showResult = t >= T.result
  const r = ease((t - T.result) / (T.resultEnd - T.result))
  const hookOutAmt = swap.amountOut
  const uniOut = data.uniswap.out
  const swapAtHook = prog(T.swapIn, 0.7)
  const dustP = (i: number) => prog(T.dust0 + i * T.dustStep, T.dustTravel)
  const updP = (j: number) => prog(T.upd0 + j * T.updStep, T.updTravel)
  const updated = new Map<string, number>(swap.updates.map((idx, j) => [makerOfUpdate(idx), j]))
  const fillIdx = makers.indexOf(swap.fill.maker)
  const fillP = prog(T.fillLine, 0.9)
  const fillA = pillTop(fillIdx), fillB = swapTop
  const fillC1: Pt = { x: fillA.x, y: -12 }, fillC2: Pt = { x: fillB.x, y: -12 }

  const phase = t < T.swapIn ? 0 : t < T.upd0 ? 1 : !landed ? 2 : 3
  const position = !landed ? Math.min(data.block.txCount, filled) : swap.index
  const captions = [
    `Titan builds block ${fmtInt(data.block.number)}, ${data.block.txCount} transactions in order.`,
    `A ${fmt(swap.amountIn, 2)} ${swap.tokenIn} swap through the pool. In beforeSwap the hook sells ${fmt(swap.dust[0].amountIn, swap.tokenIn === 'WETH' ? 5 : 1)} ${swap.tokenIn} to each of ${makers.length} makers.`,
    `The builder places the updates of ${nUpd} makers directly above the swap, at positions ${swap.updates[0]} to ${swap.updates[nUpd - 1]}.`,
    `The swap lands at position ${swap.index} and fills through ${swap.fill.maker}.`,
  ]
  const fs = L.font

  const Bar = ({ label, value, shown, hot }: { label: string; value: number; shown: number; hot?: boolean }) => (
    <div>
      <div className="flex items-baseline justify-between gap-3 mb-1.5">
        <span className="text-[13px] mut">{label}</span>
        <span className={'mono text-[17px] sm:text-[20px] ' + (hot ? 'c-lime' : '')}>{fmt(value * shown, swap.tokenOut === 'USDC' ? 2 : 6)} <span className="text-[11px] mut">{swap.tokenOut}</span></span>
      </div>
      <div className="h-[10px] rounded-full overflow-hidden" style={{ background: 'var(--line)' }}>
        <div className="h-full rounded-full" style={{ width: (shown * 100) + '%', background: hot ? 'var(--lime)' : 'var(--dim)', boxShadow: hot && shown > 0.9 ? '0 0 14px var(--lime)' : 'none' }} />
      </div>
    </div>
  )

  const station = (b: { x: number; y: number; w: number; h: number }, title: string, sub: string, on: boolean, color: string) => (
    <g>
      <rect x={b.x} y={b.y} width={b.w} height={b.h} rx="8" fill="var(--sub)" stroke={on ? color : 'var(--line2)'} strokeWidth={on ? 1.8 : 1.2} style={{ filter: on ? `drop-shadow(0 0 6px ${color})` : 'none', transition: 'stroke .25s' }} />
      <text x={b.x + b.w / 2} y={b.y + b.h / 2 - 2} textAnchor="middle" fontSize={fs} fontWeight="600" fill="var(--ink)" fontFamily="var(--font-mono)">{title}</text>
      <text x={b.x + b.w / 2} y={b.y + b.h / 2 + fs} textAnchor="middle" fontSize={fs - 2.5} fill="var(--mut)" fontFamily="var(--font-mono)">{sub}</text>
    </g>
  )
  const dot = (p: Pt, color: string, key: string, rad = 4.5) => <circle key={key} cx={p.x} cy={p.y} r={rad} fill={color} style={{ filter: `drop-shadow(0 0 5px ${color})` }} />

  const cells = data.txs.map((x) => {
    const pos = cellPos(x.index)
    const isSwap = x.index === swap.index
    const j = swap.updates.indexOf(x.index)
    let fill = 'var(--line)', stroke = 'none', op = 0, glow = 'none', dash: string | undefined
    if (isSwap) {
      dash = landed ? undefined : '3 2'
      stroke = landed ? 'var(--cyan)' : 'var(--dim)'
      fill = landed ? 'var(--cyan)' : 'none'
      op = 1
      glow = landed ? 'drop-shadow(0 0 7px var(--cyan))' : 'none'
    } else if (j >= 0) {
      const on = updP(j) >= 1
      dash = on ? undefined : '3 2'
      stroke = on ? 'var(--amber)' : 'var(--dim)'
      fill = on ? 'var(--amber)' : 'none'
      op = 1
      glow = on ? 'drop-shadow(0 0 7px var(--amber))' : 'none'
    } else op = (model.rank.get(x.index) ?? 0) < filled ? 0.38 : 0
    return <rect key={x.index} x={pos.x} y={pos.y} width={L.cw} height={L.ch} rx="2.5" fill={fill} stroke={stroke} strokeWidth="1.2" strokeDasharray={dash} opacity={op || (j >= 0 || isSwap ? 1 : 0)} style={{ filter: glow }} />
  })
  // Labels under the special cells, on two levels so the names do not overlap.
  const labels = [...swap.updates, swap.index].map((idx, k) => {
    const pos = cellPos(idx)
    const isSwap = idx === swap.index
    const j = swap.updates.indexOf(idx)
    const on = isSwap ? landed : updP(j) >= 1
    const name = isSwap ? 'swap' : makerOfUpdate(idx)
    const yy = pos.y + L.ch + 4 + (k % 2) * (fs + 1)
    return (
      <g key={idx} opacity={on ? 1 : 0.5}>
        <line x1={pos.x + L.cw / 2} x2={pos.x + L.cw / 2} y1={pos.y + L.ch} y2={yy + 1} stroke="var(--dim)" strokeWidth="0.8" />
        <text x={pos.x + L.cw / 2} y={yy + fs - 1} textAnchor="middle" fontSize={narrow ? 7.5 : fs - 1.5} fontFamily="var(--font-mono)" fill={isSwap ? 'var(--cyan)' : 'var(--amber)'}>{narrow ? name : idx + ' ' + name}</text>
      </g>
    )
  })

  return (
    <div ref={box} className="card bkwrap" style={{ padding: narrow ? 14 : 18 }}>
      <div className="flex items-center justify-between gap-3 flex-wrap mb-2">
        <div className="mono text-[12px] sm:text-[13px]">
          <span className="mut">Block</span> <a className="c-cyan" target="_blank" rel="noreferrer" href={config.etherscan + '/block/' + data.block.number}>{fmtInt(data.block.number)}</a>
          <span className="mut"> · {data.block.builder} · position </span><span className="c-amber tabular-nums inline-block min-w-[3ch]">{position}</span><span className="mut"> of {data.block.txCount}</span>
        </div>
        {!reduced && <button className="small" onClick={() => { setT(0); setRun((n) => n + 1) }} aria-label="Replay the animation">Replay</button>}
      </div>

      <svg viewBox={`0 -10 ${L.W} ${L.H + 10}`} className="w-full h-auto block mx-auto" style={{ maxWidth: narrow ? '100%' : 1060 }} role="img"
        aria-label={`The swap reaches the hook, the hook sells dust to ${makers.length} makers, the updates of ${nUpd} makers land at positions ${swap.updates[0]} to ${swap.updates[nUpd - 1]} of block ${data.block.number}, and the swap at ${swap.index} fills through ${swap.fill.maker}`}>
        {/* the line from the swap to the hook, and the dust lines */}
        <line x1={swapOut.x} y1={swapOut.y} x2={hookIn.x} y2={hookIn.y} stroke="var(--line2)" strokeWidth="1.2" strokeDasharray="4 3" />
        {makers.map((m, i) => {
          const a = hookOut, b = pillBottom(i)
          const c1: Pt = narrow ? { x: a.x, y: a.y + 12 } : { x: a.x + 40, y: a.y }
          const c2: Pt = { x: b.x, y: b.y + (narrow ? 8 : 24) }
          const p = dustP(i)
          return (
            <g key={m}>
              <path d={`M${a.x},${a.y} C${c1.x},${c1.y} ${c2.x},${c2.y} ${b.x},${b.y}`} fill="none" stroke={p > 0 ? 'var(--mut)' : 'var(--line)'} strokeWidth="1" strokeDasharray="3 3" />
              {p > 0 && p < 1 && dot(bez(a, c1, c2, b, p), 'var(--mut)', 'd' + i, 3.5)}
            </g>
          )
        })}
        {/* the fill line from the maker that filled back to the swap */}
        {fillP > 0 && <path d={`M${fillA.x},${fillA.y} C${fillC1.x},${fillC1.y} ${fillC2.x},${fillC2.y} ${fillB.x},${fillB.y}`} fill="none" stroke="var(--lime)" strokeWidth="1.2" strokeDasharray="4 3" opacity="0.7" />}
        {fillP > 0 && fillP < 1 && dot(bez(fillA, fillC1, fillC2, fillB, fillP), 'var(--lime)', 'fill', 5.5)}

        {station(L.swapSt, 'Swap', fmt(swap.amountIn, 2) + ' ' + swap.tokenIn + (narrow ? '' : ', flash-borrowed'), swapAtHook > 0, 'var(--cyan)')}
        {station(L.hookSt, 'Hook', 'beforeSwap', swapAtHook >= 1, 'var(--cyan)')}
        {swapAtHook > 0 && swapAtHook < 1 && dot(lerp(swapOut, hookIn, swapAtHook), 'var(--cyan)', 'sw', 5)}

        {makers.map((m, i) => {
          const b = pillBox(i)
          const lit = dustP(i) >= 1
          const hasUpd = updated.has(m)
          const upd = hasUpd && updP(updated.get(m)!) > 0
          const isFill = landed && m === swap.fill.maker
          const col = isFill ? 'var(--lime)' : upd ? 'var(--amber)' : lit ? 'var(--mut)' : 'var(--dim)'
          return (
            <g key={m}>
              <rect x={b.x} y={b.y} width={b.w} height={b.h} rx={b.h / 2} fill="var(--sub)" stroke={col} strokeWidth={isFill || upd ? 1.8 : 1.1} style={{ filter: isFill || upd ? `drop-shadow(0 0 6px ${col})` : 'none' }} />
              <text x={b.x + b.w / 2} y={b.y + b.h / 2 + fs / 3} textAnchor="middle" fontSize={fs} fontFamily="var(--font-mono)" fill={col}>{m}</text>
            </g>
          )
        })}

        {/* the updates travelling from the makers into their cells */}
        {swap.updates.map((idx, j) => {
          const m = makerOfUpdate(idx)
          const mi = makers.indexOf(m)
          const p = updP(j)
          if (mi < 0 || p <= 0 || p >= 1) return null
          const c = cellPos(idx)
          return dot(lerp(pillBottom(mi), { x: c.x + L.cw / 2, y: c.y }, ease(p)), 'var(--amber)', 'u' + j, 5)
        })}

        {cells}
        {labels}
      </svg>

      <div className="grid gap-4 mt-3 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] items-start">
        <div className="min-w-0">
          <ol className="grid gap-1 text-[13px] leading-snug">
            {captions.map((c, i) => (
              <li key={i} className={'bkstep ' + (i === phase ? 'now' : i < phase ? 'past' : '')}>{c}</li>
            ))}
          </ol>
          <div className="mt-2 flex flex-wrap gap-x-4 gap-y-1">
            {swap.updates.map((idx) => (
              <a key={idx} className="addr !text-[10.5px]" target="_blank" rel="noreferrer" href={config.etherscan + '/tx/' + data.txs[idx].hash}>{idx} {makerOfUpdate(idx)}</a>
            ))}
            <a className="addr !text-[10.5px]" target="_blank" rel="noreferrer" href={config.etherscan + '/tx/' + swap.hash}>{swap.index} swap</a>
          </div>
        </div>

        <div className="subcard p-3 min-w-0" style={{ opacity: showResult ? 1 : 0.35, transition: 'opacity .4s' }}>
          <div className="label mb-2">{fmt(swap.amountIn, 2)} {swap.tokenIn} in, {swap.tokenOut} out</div>
          <div className="grid gap-3">
            <Bar label={'Uniswap pool (' + data.uniswap.best.replace('Uniswap ', '') + ')'} value={uniOut} shown={showResult ? r : 0} />
            <Bar label="With the hook" value={hookOutAmt} shown={showResult ? r : 0} hot />
          </div>
          <div className="mt-2 flex items-baseline justify-between gap-3">
            <span className="note !text-[11px]">Uniswap’s best pool at the parent block</span>
            <span className="mono text-[17px] sm:text-[22px] c-lime whitespace-nowrap" style={{ opacity: r > 0.95 ? 1 : 0, transition: 'opacity .3s' }}>+{fmt(data.bps, 2)} bps</span>
          </div>
        </div>
      </div>
    </div>
  )
}

// A small version for the Swap page: the block with the makers' updates in front of the swap, replayed when `k` changes.
export function MiniBlock({ updates, names, k }: { updates: number; names: string[]; k: string }) {
  const n = Math.min(Math.max(updates, 0), 6)
  const cells = [...Array(7).fill('other'), ...Array(n).fill('upd'), 'swap', ...Array(5).fill('other')] as Array<'other' | 'upd' | 'swap'>
  return (
    <div key={k} className="mini" aria-label={updates > 0 ? `Block with the updates of ${updates} makers in front of the swap` : 'Block without maker updates'}>
      {cells.map((c, i) => (
        <i key={i} className={'mb mb-' + c} style={{ animationDelay: (i * 70) + 'ms' }} />
      ))}
      <span className="note ml-2 self-center">{updates > 0 ? updates + ' makers in Titan’s state' + (names.length ? ': ' + names.slice(0, 4).join(', ') + (names.length > 4 ? ', …' : '') : '') : 'no makers in the quote'}</span>
    </div>
  )
}
