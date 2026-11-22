import { useEffect, useRef, useState } from 'react'
import { config } from '../config'
import { fmt, fmtInt, shortAddr } from '../lib/format'
import { readReferenceAt, type ReferenceReading } from '../lib/blocks'
import { buildPreset, encodeTryRebalance, PRESETS, priceToTick, readDomain, signIntent, simulateRebalance, signer, signerIsStandIn, type Domain, type Intent, type Verdict } from '../lib/intent'
import type { VaultState } from '../lib/vault'
import { SectionHead, Reveal } from './ui'

type EthWindow = { ethereum?: { request: (a: { method: string; params?: unknown[] }) => Promise<unknown> } }
const getEth = () => (window as unknown as EthWindow).ethereum

export function Console({ vault, venues, latestBlock }: { vault: VaultState | null; venues: string[]; latestBlock: bigint }) {
  const pool = vault?.price ?? 1714
  const spacing = vault?.tickSpacing ?? 10
  const nonce = vault?.nonce ?? 1n

  const [lo, setLo] = useState(pool * 0.99)
  const [hi, setHi] = useState(pool * 1.01)
  const [boundMode, setBoundMode] = useState(0)
  const [maxDev, setMaxDev] = useState(30)
  const [swapAmt, setSwapAmt] = useState(0)
  const [shortfall, setShortfall] = useState(30)
  const [preset, setPreset] = useState('honest')
  const [domain, setDomain] = useState<Domain | null>(null)
  const [signed, setSigned] = useState<{ intent: Intent; sig: `0x${string}`; key: string } | null>(null)
  const [verdict, setVerdict] = useState<Verdict | null>(null)
  const [busy, setBusy] = useState(false)
  const [readOut, setReadOut] = useState<ReferenceReading | null>(null)
  const [readBusy, setReadBusy] = useState(false)
  const [record, setRecord] = useState<string | null>(null)
  const [hasWallet, setHasWallet] = useState(false)

  const didInit = useRef(false)
  useEffect(() => { setHasWallet(typeof getEth() !== 'undefined') }, [])
  useEffect(() => { readDomain().then(setDomain).catch(() => {}) }, [])
  // centre the sliders on the live pool price once, when it first arrives
  useEffect(() => { if (vault && !didInit.current) { didInit.current = true; setLo(vault.price * 0.99); setHi(vault.price * 1.01) } }, [vault])

  const payloadKey = `${lo}|${hi}|${boundMode}|${maxDev}|${swapAmt}|${shortfall}|${nonce}`
  const stale = signed != null && signed.key !== payloadKey

  const applyPreset = (id: string) => {
    const it = buildPreset(id, pool, spacing, nonce)
    setLo(Math.pow(1.0001, it.tickLower) * 1e12)
    setHi(Math.pow(1.0001, it.tickUpper) * 1e12)
    setBoundMode(it.boundMode)
    setMaxDev(it.maxDeviationBps)
    setSwapAmt(Number(it.swapAmountIn) / 1e6)
    setShortfall(it.maxShortfallBps)
    setPreset(id)
    setSigned(null)
    setVerdict(null)
  }

  const doRead = async () => {
    setReadBusy(true)
    setReadOut(null)
    try { setReadOut(await readReferenceAt('latest')) } catch { setReadOut({ ok: false, errorName: 'Unavailable' }) }
    setReadBusy(false)
  }

  const doSign = async () => {
    setBusy(true)
    setVerdict(null)
    try {
      const dom = domain ?? (await readDomain())
      setDomain(dom)
      const intent: Intent = {
        tickLower: priceToTick(lo, spacing),
        tickUpper: priceToTick(hi, spacing),
        boundMode,
        maxDeviationBps: maxDev,
        swapZeroForOne: swapAmt > 0,
        swapAmountIn: BigInt(Math.round(swapAmt * 1e6)),
        maxShortfallBps: shortfall,
        deadline: BigInt(Math.floor(Date.now() / 1000) + 600),
        nonce,
      }
      const sig = await signIntent(intent, dom)
      setSigned({ intent, sig, key: payloadKey })
    } catch (e) {
      setVerdict({ kind: 'error', title: 'Signing failed', plain: (e as Error).message, limit: '' })
    }
    setBusy(false)
  }

  const doSend = async () => {
    if (!signed) { setVerdict({ kind: 'error', title: 'Nothing signed yet', plain: 'Press “sign with the published key” first. The hook only accepts signed intents.', limit: '' }); return }
    if (stale) { setVerdict({ kind: 'error', title: 'Intent changed after signing', plain: 'The signature no longer matches the intent. Re-sign before sending.', limit: '' }); return }
    setBusy(true)
    setRecord(null)
    try { setVerdict(await simulateRebalance(signed.intent, signed.sig)) } catch (e) { setVerdict({ kind: 'error', title: 'Simulation failed', plain: (e as Error).message, limit: '' }) }
    setBusy(false)
  }

  const doRecord = async () => {
    const eth = getEth()
    if (!eth || !signed) return
    setBusy(true)
    setRecord(null)
    try {
      const accounts = (await eth.request({ method: 'eth_requestAccounts' })) as string[]
      const data = encodeTryRebalance(signed.intent, signed.sig)
      const hash = (await eth.request({ method: 'eth_sendTransaction', params: [{ from: accounts[0], to: config.hook, data }] })) as string
      setRecord(hash)
    } catch (e) {
      setVerdict({ kind: 'error', title: 'Wallet declined', plain: (e as Error).message ?? 'The wallet did not send the transaction.', limit: '' })
    }
    setBusy(false)
  }

  const presetDef = PRESETS.find((p) => p.id === preset)
  const ok = verdict?.kind === 'executed'

  return (
    <Reveal id="console" className="card panelpad mt-4" >
      <SectionHead num="05" eyebrow="curator console · no wallet needed" title={<>Try it<span className="c-red">.</span></>} badge={<span className="badge">›_ sandbox</span>} />
      <p className="mut text-[13.5px] leading-relaxed max-w-2xl mt-3 mb-2">
        Three steps. The page signs with the published key, and the hook’s verdict is a simulation against mainnet’s current state.
      </p>
      {signerIsStandIn && (
        <div className="term p-3 mb-5 text-[11.5px] mut">
          <span className="c-amber">placeholder key /</span> the published key is 64 zeros until launch — not a valid signing key. The console signs with a labelled stand-in (<span className="mono">{shortAddr(signer.address)}</span>); the hook refuses it as <span className="c-red">not the curator’s key</span>. At launch the real key is published here.
        </div>
      )}

      <div className="grid lg:grid-cols-3 gap-4">
        {/* step 1 */}
        <div className="subcard p-5 flex flex-col">
          <div className="flex items-center gap-2 mb-3"><span className="mono text-[11px] c-cyan">01</span><span className="label">Read the market</span></div>
          <h3 className="font-semibold text-[16px] mb-3">Read the market makers’ price now</h3>
          <button className="btn w-full mb-3" onClick={doRead} disabled={readBusy}>{readBusy ? 'reading…' : '⟳ read latest block'}</button>
          <div className="term p-3 flex-1 min-h-[220px] text-[11.5px] overflow-y-auto">
            {!readOut ? (
              <div className="dim">// seven maker quotes + median,<br />// straight from the latest block.<br />// press the button.</div>
            ) : (
              <div>
                <div className="dim">&gt; eth_call priceReference.tryRead() @ latest</div>
                <div className="c-cyan">block {fmtInt(latestBlock)}</div>
                {readOut.ok ? (
                  <>
                    <div className="c-lime">reference formed ✓</div>
                    <div>mid <span className="c-amber">{fmt(readOut.mid!)}</span> · bid {fmt(readOut.bestBid!)} · ask {fmt(readOut.bestAsk!)}</div>
                    <div>venues used: {readOut.venuesUsed} of {venues.length}</div>
                    <div className="dim">band ±0.30%: {fmt(readOut.mid! * 0.997)} – {fmt(readOut.mid! * 1.003)}</div>
                  </>
                ) : (
                  <>
                    <div className="c-red">no fresh makers’ price in this block</div>
                    {readOut.errorName === 'InsufficientVenues' && readOut.errorArgs && (
                      <div className="mut">{readOut.errorArgs.quoted ?? '?'} quoted · {readOut.errorArgs.used ?? '?'} used · {readOut.errorArgs.required ?? '?'} required</div>
                    )}
                    {readOut.errorName && readOut.errorName !== 'InsufficientVenues' && <div className="mut">revert: {readOut.errorName}</div>}
                    <div className="dim mt-1">// makers only publish a quote when a taker<br />// trades with them in this block. usually none has.</div>
                    <div className="mt-1">{venues.slice(0, 9).map((v, i) => <div key={v}>MK-{String(i + 1).padStart(2, '0')} {shortAddr(v)} <span className="dim">asleep</span></div>)}</div>
                  </>
                )}
                <span className="blink" />
              </div>
            )}
          </div>
        </div>

        {/* step 2 */}
        <div className="subcard p-5 flex flex-col">
          <div className="flex items-center gap-2 mb-3"><span className="mono text-[11px] c-cyan">02</span><span className="label">Build & sign the intent</span></div>
          <h3 className="font-semibold text-[16px] mb-3">Sign an intent with the public key</h3>
          <div className="flex flex-wrap gap-1.5 mb-4">
            {PRESETS.map((p) => <button key={p.id} className={'preset ' + (preset === p.id ? 'on' : '')} onClick={() => applyPreset(p.id)} title={p.blurb}>{p.label}</button>)}
          </div>
          {presetDef && <div className="note mb-3">{presetDef.blurb}</div>}
          <div className="space-y-3 flex-1">
            <div>
              <div className="flex justify-between mono text-[11px] mb-1.5"><span className="mut">range lower</span><span className="c-cyan">{fmt(lo)}</span></div>
              <input type="range" min={pool * 0.97} max={pool * 1.03} step={0.5} value={lo} onChange={(e) => { setLo(Number(e.target.value)); setPreset('') }} aria-label="Range lower price" />
            </div>
            <div>
              <div className="flex justify-between mono text-[11px] mb-1.5"><span className="mut">range upper</span><span className="c-cyan">{fmt(hi)}</span></div>
              <input type="range" min={pool * 0.97} max={pool * 1.03} step={0.5} value={hi} onChange={(e) => { setHi(Number(e.target.value)); setPreset('') }} aria-label="Range upper price" />
            </div>
            <div className="grid grid-cols-2 gap-2">
              <div>
                <div className="mono text-[10.5px] mut mb-1">bound mode</div>
                <div className="flex gap-1.5">
                  <button className={'preset ' + (boundMode === 0 ? 'on' : '')} onClick={() => { setBoundMode(0); setPreset('') }}>Centre</button>
                  <button className={'preset ' + (boundMode === 1 ? 'on' : '')} onClick={() => { setBoundMode(1); setPreset('') }}>Inside</button>
                </div>
              </div>
              <div>
                <div className="mono text-[10.5px] mut mb-1">max deviation bps</div>
                <input type="number" value={maxDev} min={0} max={100} onChange={(e) => { setMaxDev(Number(e.target.value)); setPreset('') }} />
              </div>
            </div>
            <div className="grid grid-cols-2 gap-2">
              <div>
                <div className="mono text-[10.5px] mut mb-1">swap · sell USDC</div>
                <input type="number" value={swapAmt} min={0} step={0.1} onChange={(e) => { setSwapAmt(Number(e.target.value)); setPreset('') }} />
              </div>
              <div>
                <div className="mono text-[10.5px] mut mb-1">max shortfall bps</div>
                <input type="number" value={shortfall} min={0} max={500} onChange={(e) => { setShortfall(Number(e.target.value)); setPreset('') }} />
              </div>
            </div>
            <div className="mono text-[10.5px] dim">pool price {fmt(pool)} · nonce {nonce.toString()} · deadline +10 min</div>
          </div>
          <button className="btn w-full mt-4" onClick={doSign} disabled={busy}>✎ sign with published key</button>
          <div className="mono text-[10.5px] mt-3 break-all dim min-h-[40px]">
            {signed ? (stale ? <span className="c-red">intent changed after signing — re-sign before sending</span> : <><span className="c-lime">signed ✓ nonce {signed.intent.nonce.toString()}</span><br /><span className="c-amber">{signed.sig.slice(0, 66)}…</span></>) : '// signature appears here'}
          </div>
        </div>

        {/* step 3 */}
        <div className="subcard p-5 flex flex-col" style={{ borderColor: 'var(--line2)' }}>
          <div className="flex items-center gap-2 mb-3"><span className="mono text-[11px] c-cyan">03</span><span className="label">The hook’s verdict</span></div>
          <h3 className="font-semibold text-[16px] mb-3">Send it</h3>
          <button className="btn btn-hot w-full mb-3" onClick={doSend} disabled={busy}>{busy ? 'checking…' : '→ send to the hook'}</button>
          <div className="subcard p-4 min-h-[96px] mb-3">
            {!verdict ? (
              <div className="mono text-[11.5px] dim">// verdict lands here: executed, or refused<br />// with the reason in plain words and the<br />// limit it hit, drawn on the leash below.</div>
            ) : (
              <div>
                <div className="mb-2"><span className={'chip ' + (verdict.kind === 'executed' ? 'chip-lime' : verdict.kind === 'refused' ? 'chip-red' : 'chip-amber')}>{verdict.kind === 'executed' ? 'EXECUTED' : verdict.kind === 'refused' ? 'REFUSED' : 'NOTE'}</span></div>
                <div className={'font-semibold text-[15px] mb-1 ' + (verdict.kind === 'executed' ? 'c-lime' : verdict.kind === 'refused' ? 'c-red' : 'c-amber')}>{verdict.title}</div>
                <div className="text-[12.5px] mut leading-relaxed">{verdict.plain}</div>
                {verdict.limit && <div className="mono text-[10.5px] c-amber mt-2">limit: {verdict.limit}</div>}
              </div>
            )}
          </div>
          {hasWallet && signed && !stale && (
            <button className="btn w-full mb-3" onClick={doRecord} disabled={busy}>⛓ Put it on the record (your wallet)</button>
          )}
          {record && <div className="mono text-[10.5px] mb-3 break-all"><span className="c-lime">sent ✓</span> <a className="addr" href={config.etherscan + '/tx/' + record} target="_blank" rel="noopener">{record}</a> <span className="dim">— leaves a Refused event on chain</span></div>}
          <div className="label mb-1.5">The leash, drawn</div>
          <MiniLeash lo={lo} hi={hi} refPrice={pool} ok={ok} />
          <div className="note mt-2">amber = allowed centre band ±0.30% · hatched = ends must stay ≥0.20% out · reference is the pool price here (makers usually silent)</div>
          <div className="note mt-1">simulation against mainnet’s current state · nothing is broadcast unless you put it on the record</div>
        </div>
      </div>
    </Reveal>
  )
}

function MiniLeash({ lo, hi, refPrice, ok }: { lo: number; hi: number; refPrice: number; ok: boolean }) {
  const W = 600, H = 118
  const span = refPrice * 0.012
  const X = (v: number) => Math.max(6, Math.min(W - 6, ((v - (refPrice - span)) / (2 * span)) * W))
  const bandL = X(refPrice * 0.997), bandR = X(refPrice * 1.003)
  const endL = X(refPrice * 0.998), endR = X(refPrice * 1.002)
  const c = (lo + hi) / 2
  const col = ok ? 'var(--lime)' : 'var(--red)'
  const x1 = X(lo), x2 = X(hi)
  return (
    <svg viewBox={`0 0 ${W} ${H}`} className="w-full block">
      <defs>
        <pattern id="hatch" width="6" height="6" patternTransform="rotate(45)" patternUnits="userSpaceOnUse">
          <line x1="0" y1="0" x2="0" y2="6" stroke="var(--red)" strokeWidth="1.5" opacity="0.35" />
        </pattern>
      </defs>
      <line x1="0" y1="62" x2={W} y2="62" className="svg-grid" />
      <rect x={bandL} y={30} width={Math.max(0, bandR - bandL)} height={64} fill="var(--amber)" opacity="0.12" />
      <rect x={endL} y={30} width={Math.max(0, endR - endL)} height={64} fill="url(#hatch)" />
      <line x1={X(refPrice)} y1={22} x2={X(refPrice)} y2={100} stroke="var(--amber)" strokeWidth="1.5" strokeDasharray="4 3" />
      <text className="svg-txt" x={X(refPrice)} y={14} textAnchor="middle" style={{ fill: 'var(--amber)' }}>ref {fmt(refPrice)}</text>
      <text className="svg-txt" x={bandL - 4} y={108} textAnchor="end">−0.30%</text>
      <text className="svg-txt" x={bandR + 4} y={108}>+0.30%</text>
      <rect x={x1} y={46} width={Math.max(2, x2 - x1)} height={32} rx={4} fill={col} opacity="0.18" stroke={col} strokeWidth="1.5" />
      <circle cx={X(c)} cy={62} r={5} fill={col} stroke="var(--bg)" strokeWidth="2" />
      <text className="svg-txt" x={Math.max(30, Math.min(W - 30, X(c)))} y={40} textAnchor="middle" style={{ fill: col }}>centre {fmt(c)}</text>
    </svg>
  )
}
