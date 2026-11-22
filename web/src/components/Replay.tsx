import { useEffect, useRef, useState } from 'react'
import { fmt, fmtInt, EM } from '../lib/format'
import type { Showcase, ReplayBlock } from '../lib/showcase'
import { SectionHead, Reveal } from './ui'

const CONTEXT = 'A Binance hot wallet was drained that evening. The makers stopped quoting between 20:20 and 20:30 UTC.'

export function Replay({ showcase }: { showcase: Showcase | null }) {
  const rp = showcase?.replay29Oct
  const [t, setT] = useState(0)
  const [playing, setPlaying] = useState(false)
  const raf = useRef<number | null>(null)

  const stop = () => { setPlaying(false); if (raf.current) cancelAnimationFrame(raf.current) }
  const play = () => {
    if (playing) { stop(); return }
    setPlaying(true)
    let cur = t >= 0.999 ? 0 : t
    let last = performance.now()
    const step = (now: number) => {
      cur = Math.min(1, cur + (now - last) / 3500)
      last = now
      setT(cur)
      if (cur >= 1) { setPlaying(false); return }
      raf.current = requestAnimationFrame(step)
    }
    raf.current = requestAnimationFrame(step)
  }
  useEffect(() => () => { if (raf.current) cancelAnimationFrame(raf.current) }, [])

  if (!rp) return <Reveal id="oct-29" className="card panelpad mt-4"><div className="note">replay loading…</div></Reveal>

  const before = rp.before
  const after = rp.after
  const sel: 'before' | 'after' = t < 0.5 ? 'before' : 'after'
  const b: ReplayBlock = sel === 'before' ? before : after
  const makers = b.makers ?? []
  const hasRef = b.referencePrice != null

  interface LogLine { on: boolean; cls: string; txt: string }
  const log: LogLine[] = [
    { on: true, cls: 'hit-lime', txt: `${before.timeUtc} · block ${fmtInt(before.block)} — ${before.makersQuoting} of ${before.makersTotal} makers quote. Reference ${before.referencePrice != null ? fmt(before.referencePrice) : EM}.` },
  ]
  if (before.swap) {
    const bps = before.swap.vsMidBps
    const bpsTxt = (bps > 0 ? '+' : bps < 0 ? '−' : '') + fmt(Math.abs(bps), 2) + ' bps'
    log.push({ on: true, cls: 'hit-lime', txt: `rebalance executed · ${fmt(before.swap.soldWeth, 0)} WETH sold to ${before.swap.toMaker} at ${bpsTxt} from the mid.` })
  }
  log.push({ on: true, cls: 'hit-red', txt: CONTEXT })
  log.push({ on: sel === 'after', cls: 'hit-red', txt: `${after.timeUtc} · block ${fmtInt(after.block)} — ${after.makersQuoting} of ${after.makersTotal} makers quote. No reference.` })
  if (after.refusals?.length) {
    log.push({ on: sel === 'after', cls: 'hit-red', txt: `${after.refusals.length} intents refused — ${after.refusals[0].refused}.` })
  }
  if (after.exit) {
    log.push({ on: sel === 'after', cls: 'hit', txt: `depositor withdrew ${fmt(after.exit.withdrawnUsdc)} USDC + ${fmt(after.exit.withdrawnWeth, 4)} WETH · ${after.exit.sharesLeft} shares left.` })
  }

  const v3 = b.uniswapV3Price
  const v3Delta = b.uniswapV3VsLastReferenceBps

  return (
    <Reveal id="oct-29" className="card panelpad mt-4">
      <SectionHead num="03" eyebrow="replay · two measured blocks" title={<>29 October 2026<span className="c-cyan">.</span></>} badge={<span className="badge">▦ scrubbable</span>} />
      <p className="mut text-[13.5px] leading-relaxed max-w-2xl mt-3 mb-5">{CONTEXT}</p>

      <div className="subcard p-5 sm:p-6" style={{ borderColor: 'var(--line2)' }}>
        <div className="flex flex-wrap items-center justify-between gap-3 mb-5">
          <div className="flex items-center gap-3">
            <button className="btn !py-2" onClick={play}>{playing ? '❚❚ pause' : '▶ play'}</button>
            <span className={'chip ' + (sel === 'before' ? 'chip-lime' : 'chip-red')}>{sel === 'before' ? 'block 1 of 2' : 'block 2 of 2'}</span>
          </div>
          <div className="text-right">
            <div className="mono font-semibold text-[20px] c-cyan">{fmtInt(b.block)}</div>
            <div className="mono text-[11px] mut">{b.timeUtc} UTC · {b.builder}</div>
          </div>
        </div>

        <div className="grid lg:grid-cols-5 gap-6">
          <div className="lg:col-span-3">
            <div className="label mb-2">Nine market makers · {b.makersQuoting} of {b.makersTotal} quoting</div>
            <div className="grid grid-cols-3 gap-2">
              {makers.map((m) => (
                <div key={m.id} className={'mk ' + (m.quoted ? 'awake' : 'dark')} title={m.address + (m.noQuote ? ' — ' + m.noQuote : '')}>
                  <span className="mono text-[9.5px] dim">{m.id}</span>
                  <span className={'mono text-[11px] font-medium ' + (m.quoted ? 'c-lime' : 'dim')}>{m.price != null ? fmt(m.price) : 'no quote'}</span>
                  {!m.quoted && m.noQuote && <span className="mono text-[8px] dim text-center px-1 leading-tight">{m.noQuote}</span>}
                </div>
              ))}
            </div>
            <div className="grid grid-cols-3 gap-2 mt-4">
              <div className="subcard p-3 text-center">
                <div className="label mb-1">Reference</div>
                <div className={'mono font-semibold text-[14px] ' + (hasRef ? 'c-amber' : 'c-red')}>{hasRef ? 'FORMED' : 'ABSENT'}</div>
                <div className="note">{hasRef ? fmt(b.referencePrice!) : 'no maker quotes'}</div>
              </div>
              <div className="subcard p-3 text-center">
                <div className="label mb-1">Uniswap v3 pool</div>
                <div className="mono font-semibold text-[14px]">{v3 != null ? fmt(v3) : EM}</div>
                <div className="note">{v3Delta != null ? (v3Delta > 0 ? '+' : '') + fmt(v3Delta / 100, 1) + '% vs last reference' : 'at this block'}</div>
              </div>
              <div className="subcard p-3 text-center" style={{ borderColor: 'var(--lime)' }}>
                <div className="label mb-1">LP exit</div>
                <div className="mono font-semibold text-[13px] c-lime pt-0.5">{sel === 'before' ? 'OPEN' : '0 SHARES LEFT'}</div>
                <div className="note">{sel === 'before' ? 'withdraw in any block' : 'depositor withdrew everything'}</div>
              </div>
            </div>
            <div className="mt-5">
              <div className="flex justify-between mono text-[10px] dim mb-1.5 gap-2 flex-wrap">
                <span>{before.timeUtc} · {fmtInt(before.block)}</span>
                <span className="c-red">20:20–20:30 · makers stop quoting</span>
                <span>{after.timeUtc} · {fmtInt(after.block)}</span>
              </div>
              <input type="range" min={0} max={1000} value={Math.round(t * 1000)} aria-label="Scrub between the two measured blocks"
                onChange={(e) => { stop(); setT(Number(e.target.value) / 1000) }} />
              <div className="note mt-1">two measured blocks · scrub or play to switch between them</div>
            </div>
          </div>
          <div className="lg:col-span-2">
            <div className="label mb-2">Block log</div>
            <div className="space-y-2 mono text-[11.5px] leading-relaxed max-h-[340px] overflow-y-auto pr-1">
              {log.map((e, i) => (
                <div key={i} className={'logline ' + (e.on ? e.cls : '')}>{e.txt}</div>
              ))}
            </div>
          </div>
        </div>
      </div>
    </Reveal>
  )
}
