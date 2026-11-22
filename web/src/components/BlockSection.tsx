import { useEffect, useMemo, useState } from 'react'
import { fmt, fmtInt, shortAddr, EM } from '../lib/format'
import { readReferenceAt, type BlockInfo, type ReferenceReading } from '../lib/blocks'
import type { Showcase } from '../lib/showcase'
import { SectionHead, Reveal, Loading } from './ui'

interface StripItem {
  key: string
  number: bigint
  builder: string
  kind: 'measured' | 'live'
  exec?: boolean
  reference?: boolean
  sub: string
}

const builderColor = (b: string) =>
  b === 'Titan' ? 'var(--amber)' : b === 'BuilderNet' ? 'var(--cyan)' : b === 'beaverbuild' ? 'var(--violet)' : b === 'Quasar' ? 'var(--lime)' : 'var(--mut)'

export function BlockSection({ blocks, showcase, venues }: { blocks: BlockInfo[]; showcase: Showcase | null; venues: string[] }) {
  const db = showcase?.doorbell
  const strip = useMemo<StripItem[]>(() => {
    const items: StripItem[] = []
    if (db) {
      for (const b of db.blocks) {
        items.push({ key: 'db-' + b.number, number: BigInt(b.number), builder: b.builder, kind: 'measured', exec: b.number === db.executedBlock, reference: b.reference, sub: b.reference ? (b.number === db.executedBlock ? (db.venuesUsed ?? db.makersWoken) + '/' + (db.referenceVenuesTotal ?? db.makersTotal) + ' venues · executed' : 'reference formed') : 'no reference' })
      }
    }
    for (const b of blocks) {
      items.push({ key: 'live-' + b.number, number: b.number, builder: b.builder, kind: 'live', sub: b.isTitan ? 'Titan · tap to read' : b.txCount + ' txs' })
    }
    return items
  }, [blocks, db])

  const [sel, setSel] = useState<string>('db-26470982')
  const [reading, setReading] = useState<ReferenceReading | null>(null)
  const [busy, setBusy] = useState(false)
  const selected = strip.find((s) => s.key === sel) ?? strip[0]

  useEffect(() => {
    if (!selected || selected.kind !== 'live') { setReading(null); return }
    let alive = true
    setBusy(true)
    setReading(null)
    readReferenceAt(selected.number)
      .then((r) => { if (alive) setReading(r) })
      .catch(() => { if (alive) setReading({ ok: false, errorName: 'Unavailable' }) })
      .finally(() => { if (alive) setBusy(false) })
    return () => { alive = false }
  }, [sel, selected?.number, selected?.kind])

  const probes = showcase?.probes

  return (
    <Reveal id="block" className="card panelpad mt-4">
      <SectionHead num="01" eyebrow="order flow · builders · maker quotes" title={<>The block you can’t see<span className="c-cyan">.</span></>} badge={<span className="badge">▦ block feed</span>} />
      <p className="mut text-[13.5px] leading-relaxed max-w-2xl mt-3 mb-5">
        Market makers put a fresh quote into a block only when a taker trades with them, and the builder <span className="mono c-cyan">Titan</span> places that quote right before the taker. In the rebalance transaction the vault first sells about <span className="mono">${fmt(db?.wakeEachUsd ?? 0.085, 2)}</span> of WETH to each of seven makers, so their quotes land in the block and the hook can read them.
      </p>

      <div className="label mb-2">Recent blocks — click one to open it</div>
      <div className="flex gap-2.5 overflow-x-auto pb-3">
        {strip.length === 0 && <Loading label="fetching recent blocks" />}
        {strip.map((b) => (
          <button key={b.key} className={'blockcard mono ' + (sel === b.key ? 'sel ' : '') + (b.exec ? 'exec' : '')} onClick={() => setSel(b.key)} aria-pressed={sel === b.key}>
            <div className="text-[12.5px] font-semibold">{fmtInt(b.number)}</div>
            <div className="text-[10px] mt-1" style={{ color: builderColor(b.builder) }}>{b.builder}{b.kind === 'measured' ? ' · measured' : ''}</div>
            <div className="text-[9.5px] dim mt-1.5">{b.sub}</div>
          </button>
        ))}
      </div>

      <div className="subcard p-5 mt-2 min-h-[280px]">
        {!selected ? <Loading /> : selected.kind === 'measured' ? (
          <MeasuredDetail item={selected} db={db!} />
        ) : (
          <LiveDetail item={selected} reading={reading} busy={busy} venues={venues} />
        )}
      </div>

      <div className="grid sm:grid-cols-3 gap-3 mt-5">
        <div className="subcard p-4">
          <div className="label mb-2">Plain read · probes</div>
          <div className="mono font-semibold text-[26px]">{probes ? probes.plainRead.hits : EM} <span className="dim text-[16px]">/</span> {probes ? probes.plainRead.of : EM}</div>
          <div className="mono text-[11px] mut mt-1">{probes?.plainRead.label ?? 'blocks with a fresh makers’ price'}</div>
        </div>
        <div className="subcard p-4" style={{ borderColor: 'var(--amber)' }}>
          <div className="label mb-2 c-amber">With the wake sales · probes</div>
          <div className="mono font-semibold text-[26px] c-amber">{probes ? probes.doorbellTitan.hits : EM} <span className="dim text-[16px]">/</span> {probes ? probes.doorbellTitan.of : EM}</div>
          <div className="mono text-[11px] mut mt-1">{probes?.doorbellTitan.label ?? 'Titan blocks with the makers’ price'}</div>
        </div>
        <div className="subcard p-4">
          <div className="label mb-2">Rebalance gas · block {db ? fmtInt(db.executedBlock) : EM}</div>
          <div className="mono font-semibold text-[26px]">{db ? fmt(db.gasEth, 5) : EM} <span className="text-[14px] mut">ETH</span></div>
          <div className="mono text-[11px] mut mt-1">wake sales + checks + move, one tx</div>
        </div>
      </div>
    </Reveal>
  )
}

function MeasuredDetail({ item, db }: { item: StripItem; db: NonNullable<Showcase['doorbell']> }) {
  const isExec = item.number === BigInt(db.executedBlock)
  const hasRef = item.reference
  const bdata = db.blocks.find((b) => b.number === Number(item.number))
  const venuesUsed = db.venuesUsed ?? db.makersWoken
  const venuesTotal = db.referenceVenuesTotal ?? db.makersTotal
  const noQuoteMakers = db.makers.filter((m) => m.price == null && m.noQuote)

  return (
    <div>
      <div className="flex flex-wrap items-center gap-3 mb-3">
        <span className="mono font-semibold text-[18px]">{fmtInt(item.number)}</span>
        <span className="chip" style={{ borderColor: builderColor(item.builder), color: builderColor(item.builder) }}>{item.builder}</span>
        {hasRef ? <span className="chip chip-lime">{venuesUsed}/{venuesTotal} venues used</span> : <span className="chip chip-red">no reference</span>}
        {isExec && <span className="chip chip-lime">rebalance executed</span>}
        {isExec && <span className="chip">signed at {fmtInt(db.signedAtBlock)} · +{Number(item.number) - db.signedAtBlock} blocks</span>}
      </div>

      {hasRef ? (
        <>
          <div className="mono text-[11px] mut mb-4">wake sales: {db.makersTotal} sent, {db.makersWoken} filled, about ${fmt(db.wakeEachUsd, 2)} each{isExec ? ' · gas ' + fmt(db.gasEth, 5) + ' ETH' : ''}</div>
          <div className="label c-amber mb-2">Quotes that live only inside this block</div>
          <div className="grid grid-cols-3 sm:grid-cols-5 gap-2 mb-3">
            {db.makers.map((m) => (
              <div key={m.id} className={'mk ' + (m.price != null ? 'awake' : 'dark')} title={m.address + (m.noQuote ? ' — ' + m.noQuote : '')}>
                <span className="mono text-[9.5px] dim">{m.id}</span>
                <span className="mono text-[11px]">{m.price != null ? fmt(m.price) : 'no quote'}</span>
                <span className="mono text-[8.5px] dim">{shortAddr(m.address)}</span>
              </div>
            ))}
            {(db.otherReferenceVenues ?? []).map((m) => (
              <div key={m.id} className="mk dark" title={m.address + (m.noQuote ? ' — ' + m.noQuote : '')}>
                <span className="mono text-[9.5px] dim">{m.id}</span>
                <span className="mono text-[10px] dim">not woken</span>
                <span className="mono text-[8.5px] dim">{shortAddr(m.address)}</span>
              </div>
            ))}
          </div>
          {noQuoteMakers.length > 0 && (
            <div className="note mb-4">
              {noQuoteMakers.map((m) => <div key={m.id}>{m.id}: {m.noQuote}</div>)}
            </div>
          )}
          <div className="grid sm:grid-cols-3 gap-3">
            <div className="subcard p-3.5">
              <div className="label mb-1">Median after outlier rejection</div>
              <div className="mono font-semibold text-[20px]">{db.referencePrice != null ? fmt(db.referencePrice) : EM}</div>
              <div className="note mt-0.5">median of {venuesUsed} quotes after outlier rejection</div>
            </div>
            <div className="subcard p-3.5" style={{ borderColor: 'var(--amber)' }}>
              <div className="label mb-1 c-amber">Reference price</div>
              <div className="mono font-semibold text-[20px] c-amber">{db.referencePrice != null ? fmt(db.referencePrice) : EM}</div>
              <div className="note mt-0.5">exists only in this block</div>
            </div>
            <div className="subcard p-3.5">
              <div className="label mb-1">Allowed centre band ±0.30%</div>
              <div className="mono font-semibold text-[15px] pt-1">{db.referencePrice != null ? fmt(db.referencePrice * 0.997) + ' – ' + fmt(db.referencePrice * 1.003) : EM}</div>
              <div className="note mt-0.5">where the range centre may live</div>
            </div>
          </div>
          <div className="term p-3.5 mt-4 text-[12px]">
            <span className="c-lime">✓ {item.sub}</span> <span className="dim">— {isExec ? 'the reference formed and the hook executed the move.' : 'the reference formed.'}</span>
          </div>
        </>
      ) : (
        <div className="term p-4 text-[12px] leading-relaxed">
          <span className="c-red">✗ no reference.</span> <span className="dim">No taker traded with a maker here, so no maker published a quote. Nothing happened. The pool still traded; LPs could still withdraw.</span>
          {bdata?.endOfBlockRead && (
            <div className="mt-2 mut">end-of-block read: {bdata.endOfBlockRead.venuesUsed} venues used, {bdata.endOfBlockRead.minVenues} required — no reference formed.</div>
          )}
          {bdata?.keeperBundle && <div className="mt-1 dim">{bdata.keeperBundle}</div>}
        </div>
      )}
    </div>
  )
}

function LiveDetail({ item, reading, busy, venues }: { item: StripItem; reading: ReferenceReading | null; busy: boolean; venues: string[] }) {
  const isTitan = item.builder === 'Titan'
  return (
    <div>
      <div className="flex flex-wrap items-center gap-3 mb-3">
        <span className="mono font-semibold text-[18px]">{fmtInt(item.number)}</span>
        <span className="chip" style={{ borderColor: builderColor(item.builder), color: builderColor(item.builder) }}>{item.builder}</span>
        <span className="chip">live block</span>
      </div>
      {!isTitan ? (
        <p className="mut text-[13.5px] leading-relaxed max-w-xl">Not a Titan block. The wake sales only land in Titan blocks — Titan is the builder that places a maker’s fresh quote right before its taker. In this block the vault did nothing: no reference, no move. The pool kept trading and withdrawals stayed open.</p>
      ) : busy ? (
        <Loading label="reading the makers’ price at this block" />
      ) : reading?.ok ? (
        <div>
          <div className="mono text-[11px] mut mb-3">a taker traded with the makers here — a fresh reference exists in this block</div>
          <div className="grid sm:grid-cols-3 gap-3">
            <div className="subcard p-3.5"><div className="label mb-1">Reference mid</div><div className="mono font-semibold text-[20px] c-amber">{fmt(reading.mid!)}</div></div>
            <div className="subcard p-3.5"><div className="label mb-1">Best bid / ask</div><div className="mono font-semibold text-[15px] pt-1">{fmt(reading.bestBid!)} / {fmt(reading.bestAsk!)}</div></div>
            <div className="subcard p-3.5"><div className="label mb-1">Venues used</div><div className="mono font-semibold text-[20px]">{reading.venuesUsed}</div><div className="note mt-0.5">of {venues.length} tracked</div></div>
          </div>
          <div className="mono text-[11px] mut mt-3">allowed centre band ±0.30%: <span className="c-amber">{fmt(reading.mid! * 0.997)} – {fmt(reading.mid! * 1.003)}</span></div>
        </div>
      ) : (
        <div>
          <div className="grid grid-cols-4 sm:grid-cols-7 gap-2 mb-4">
            {(venues.length ? venues : Array.from({ length: 7 })).map((v, i) => (
              <div key={i} className="mk dark" title={typeof v === 'string' ? v : ''}>
                <span className="mono text-[9.5px] dim">MK-{String(i + 1).padStart(2, '0')}</span>
                <span className="mono text-[11px] dim">{EM}</span>
              </div>
            ))}
          </div>
          <div className="term p-4 text-[12px] leading-relaxed">
            <span className="dim">// block opened. hidden layer:</span> <span className="c-red">empty.</span><br />
            No fresh makers’ price in this block{reading?.errorName === 'InsufficientVenues' && reading.errorArgs ? <> — <span className="c-amber">{reading.errorArgs.quoted ?? '?'} quoted, {reading.errorArgs.required ?? '?'} required</span></> : null}.<br />
            Median: <span className="dim">{EM}</span> · reference: <span className="c-red">absent</span> · band: <span className="dim">{EM}</span><br />
            <span className="c-amber">Nothing happened.</span> The hook refuses every intent without a same-block reference. The pool still traded. LPs could still withdraw.
          </div>
        </div>
      )}
    </div>
  )
}
