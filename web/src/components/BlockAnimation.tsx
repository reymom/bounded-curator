import { useEffect, useMemo, useRef, useState } from 'react'
import { config } from '../config'
import { fmt, fmtInt } from '../lib/format'

type Tx = { index: number; hash: string; from: string; to: string | null; kind: 'other' | 'update' | 'swap' }
type BlockData = {
  block: { number: number; builder: string; txCount: number }
  swap: {
    hash: string; index: number; usdcIn: number; wethOut: number; updates: number[]
    dust: Array<{ maker: string; usdcIn: number }>
    fill: { maker: string; usdcIn: number }
  }
  uniswap: { best: string; wethOut: number }
  bps: number
  txs: Tx[]
}

// Timeline, in seconds. The whole loop is TOTAL long.
const T = { fillEnd: 3.0, swapIn: 3.3, dust0: 4.0, dustStep: 0.42, upd0: 6.6, updStep: 0.5, land: 9.0, result: 9.6, resultEnd: 11.4, hold: 14.2, total: 15 }
const ease = (x: number) => { const c = Math.max(0, Math.min(1, x)); return 1 - Math.pow(1 - c, 3) }
const short = (h: string) => h.slice(0, 6) + '…' + h.slice(-4)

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
  const [t, setT] = useState(0)
  const [run, setRun] = useState(0) // bumped by the replay button
  const box = useRef<HTMLDivElement>(null)
  const visible = useRef(true)

  useEffect(() => {
    let off = false
    fetch('./data/block_26495331.json').then((r) => (r.ok ? r.json() : null)).then((j) => { if (!off && j) setData(j) }).catch((e) => console.debug('block data', e))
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
    const rank = new Map<number, number>(others.map((idx, i) => [idx, i]))
    return { special, others, rank }
  }, [data])

  if (!data || !model) return <div className="card panelpad min-h-[340px]" aria-hidden="true" />

  const { swap } = data
  const nUpd = swap.updates.length
  const nDust = swap.dust.length
  const filled = Math.floor(ease(t / T.fillEnd) * model.others.length)
  const dustLit = (i: number) => t >= T.dust0 + i * T.dustStep
  const updLit = (i: number) => t >= T.upd0 + i * T.updStep
  const landed = t >= T.land
  const swapShown = t >= T.swapIn
  const r = ease((t - T.result) / (T.resultEnd - T.result))
  const showResult = t >= T.result
  const hookOut = swap.wethOut
  const uniOut = data.uniswap.wethOut

  const phase = t < T.swapIn ? 0 : t < T.upd0 ? 1 : !landed ? 2 : 3
  const position = !landed ? Math.min(data.block.txCount, Math.max(filled, 0)) : swap.index
  const captions = [
    `Titan builds block ${fmtInt(data.block.number)}, ${data.block.txCount} transactions in order.`,
    `A ${fmtInt(swap.usdcIn)} USDC swap through the pool. In beforeSwap the hook sells ${fmt(swap.dust[0].usdcIn, 1)} USDC to each of ${nDust} makers.`,
    `The builder places the makers’ updates directly above the swap, at positions ${swap.updates[0]} to ${swap.updates[nUpd - 1]}.`,
    `The swap lands at position ${swap.index} and fills through ${swap.fill.maker}.`,
  ]

  const cellClass = (x: Tx): string => {
    if (x.index === swap.index) return landed ? 'bk bk-swap on' : swapShown ? 'bk bk-slot bk-incoming' : 'bk bk-slot'
    if (model.special.has(x.index)) {
      const i = swap.updates.indexOf(x.index)
      return updLit(i) ? 'bk bk-upd on' : 'bk bk-slot'
    }
    return (model.rank.get(x.index) ?? 0) < filled ? 'bk on' : 'bk'
  }
  const cellLabel = (x: Tx): string => (model.special.has(x.index) ? String(x.index) : '')

  const Bar = ({ label, value, shown, hot }: { label: string; value: number; shown: number; hot?: boolean }) => (
    <div>
      <div className="flex items-baseline justify-between gap-3 mb-1.5">
        <span className="text-[13px] mut">{label}</span>
        <span className={'mono text-[17px] sm:text-[20px] ' + (hot ? 'c-lime' : '')}>{fmt(value * shown, 6)} <span className="text-[11px] mut">WETH</span></span>
      </div>
      <div className="h-[10px] rounded-full overflow-hidden" style={{ background: 'var(--line)' }}>
        <div className="h-full rounded-full" style={{ width: (shown * 100) + '%', background: hot ? 'var(--lime)' : 'var(--dim)', boxShadow: hot && shown > 0.9 ? '0 0 14px var(--lime)' : 'none' }} />
      </div>
    </div>
  )

  return (
    <div ref={box} className="card panelpad bkwrap">
      <div className="flex items-center justify-between gap-3 flex-wrap mb-4">
        <div className="mono text-[12px] sm:text-[13px]">
          <span className="mut">Block</span> <a className="c-cyan" target="_blank" rel="noreferrer" href={config.etherscan + '/block/' + data.block.number}>{fmtInt(data.block.number)}</a>
          <span className="mut"> · {data.block.builder} · position </span><span className="c-amber tabular-nums inline-block min-w-[3ch]">{position}</span><span className="mut"> of {data.block.txCount}</span>
        </div>
        {!reduced && <button className="small" onClick={() => { setT(0); setRun((n) => n + 1) }} aria-label="Replay the animation">Replay</button>}
      </div>

      <div className="bkgrid" role="img" aria-label={`Block ${data.block.number}: ${nUpd} maker price updates at positions ${swap.updates[0]} to ${swap.updates[nUpd - 1]}, then the swap at position ${swap.index}`}>
        {data.txs.map((x) => <i key={x.index} className={cellClass(x)}><b>{cellLabel(x)}</b></i>)}
      </div>

      <div className="grid gap-5 mt-5 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] items-start">
        <div className="min-w-0">
          <div className="flex flex-wrap gap-2 mb-3" aria-label="Makers that received the dust sale">
            {swap.dust.map((d, i) => (
              <span key={d.maker} className={'mkpill ' + (dustLit(i) ? 'on' : '') + (dustLit(i) && landed && d.maker === swap.fill.maker ? ' fill' : '')}>{d.maker}</span>
            ))}
          </div>
          <ol className="grid gap-1.5 text-[13.5px] leading-snug">
            {captions.map((c, i) => (
              <li key={i} className={'bkstep ' + (i === phase ? 'now' : i < phase ? 'past' : '')}>{c}</li>
            ))}
          </ol>
          <div className="mt-3 flex flex-wrap gap-x-5 gap-y-1">
            {swap.updates.map((idx) => {
              const x = data.txs[idx]
              return <a key={idx} className="addr !text-[10.5px]" target="_blank" rel="noreferrer" href={config.etherscan + '/tx/' + x.hash}>{idx}: {short(x.hash)}</a>
            })}
            <a className="addr !text-[10.5px]" target="_blank" rel="noreferrer" href={config.etherscan + '/tx/' + swap.hash}>{swap.index}: {short(swap.hash)} (swap)</a>
          </div>
        </div>

        <div className="subcard p-4 min-w-0" style={{ opacity: showResult ? 1 : 0.35, transition: 'opacity .4s' }}>
          <div className="label mb-3">{fmtInt(swap.usdcIn)} USDC in, WETH out</div>
          <div className="grid gap-4">
            <Bar label={'Uniswap pool (' + data.uniswap.best.replace('Uniswap ', '') + ')'} value={uniOut} shown={showResult ? r : 0} />
            <Bar label="With the hook" value={hookOut} shown={showResult ? r : 0} hot />
          </div>
          <div className="mt-4 flex items-baseline justify-between gap-3">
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
