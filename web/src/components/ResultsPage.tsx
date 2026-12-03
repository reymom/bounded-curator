import { useEffect, useState } from 'react'
import { config } from '../config'
import { fmt, fmtInt, money } from '../lib/format'
import { PriceBySize } from './PriceBySize'
import { Reveal, SectionHead } from './ui'

type Stat = { median: number; p10: number; p90: number; win: number; worst: number }
type Group = {
  dir: 'usdc_in' | 'weth_in'
  usd: number
  states: number
  fresh: number
  hookGasMedian: number
  before: Stat
  after: { base: Stat; '1gwei': Stat; '5gwei': Stat }
  gateYesBase: number
  perState: Array<[number, number, number]> // target block, after-gas bps at the base fee, maker path filled
}
type Scorecard = {
  states: number; rows: number; firstBlock: number; lastBlock: number; reverted: number
  ethUsd: [number, number]; baseFeeGwei: [number, number]
  bestAlternativeShare: Record<string, number>
  groups: Group[]
}

const DIR_LABEL = { usdc_in: 'USDC in, WETH out', weth_in: 'WETH in, USDC out' } as const
const sgn = (v: number, d = 2) => (v >= 0 ? '+' : '−') + fmt(Math.abs(v), d)
const tone = (v: number) => (v >= 0 ? 'c-lime' : 'c-red')

// the states beyond the axis, named after the median: they sit at its edge
const outside = (g: Group, lo: number, hi: number): string => {
  const below = g.perState.filter((p) => p[1] < lo).length, above = g.perState.filter((p) => p[1] > hi).length
  return (below ? ` · ${below} below −${-lo}` : '') + (above ? ` · ${above} above ${hi}` : '')
}

function Strip({ g, lo, hi }: { g: Group; lo: number; hi: number }) {
  const W = 640, H = 44, padL = 8, padR = 8
  const x = (v: number) => padL + ((v - lo) / (hi - lo)) * (W - padL - padR)
  const ticks: number[] = []
  for (let t = Math.ceil(lo / 10) * 10; t <= hi; t += 10) ticks.push(t)
  const med = g.after.base.median
  return (
    <svg viewBox={`0 0 ${W} ${H + 14}`} className="w-full h-auto block" role="img"
      aria-label={`${DIR_LABEL[g.dir]}, ${money(g.usd, 0)}: after-gas difference over ${g.states} states, median ${sgn(med)} bps`}>
      {ticks.map((t) => <line key={t} x1={x(t)} x2={x(t)} y1={0} y2={H} className="svg-grid" />)}
      <line x1={x(0)} x2={x(0)} y1={0} y2={H} stroke="var(--ink)" strokeWidth="1.4" />
      {g.perState.map(([blk, bps, filled], i) => {
        const cy = 8 + ((i * 7) % 11) * 2.8 // fixed offsets, so the plot is the same on every render
        return (
          <circle key={blk} cx={x(Math.max(lo, Math.min(hi, bps)))} cy={cy} r="2.6"
            fill={filled ? (bps >= 0 ? 'var(--lime)' : 'var(--red)') : 'none'}
            stroke={bps >= 0 ? 'var(--lime)' : 'var(--red)'} strokeWidth="1" opacity="0.85" />
        )
      })}
      <line x1={x(med)} x2={x(med)} y1={0} y2={H} stroke="var(--amber)" strokeWidth="2" />
      {ticks.map((t) => <text key={t} x={x(t)} y={H + 11} textAnchor="middle" className="svg-txt">{t}</text>)}
    </svg>
  )
}

type Receipt = { size: string; tx: string; block: number; builder: string; path: string; out: string; gas: string }
const PUBLIC: Receipt[] = [
  { size: '1 USDC / 0.0006 WETH', tx: '0x3b781afb178ba6aca996789c20936cf2fcbcb8c01cb27795a500104c8c6dea5a', block: 26493906, builder: 'BuilderNet', path: 'makers', out: '+1.24 bps', gas: '1,606,710' },
  { size: '1 USDC / 0.0006 WETH', tx: '0xcc6aef049b8c3bfe61f4b0adb41b41824f0c56e52c327e2bb265f27c7f043222', block: 26493909, builder: 'Titan', path: 'makers', out: '+1.44 bps', gas: '1,632,589' },
  { size: '1 USDC / 0.0006 WETH', tx: '0x24876dfd2bb913fd41c969b27c64ae97e8d837c618e2aefdb9eb20ee705e3ff3', block: 26493911, builder: 'BuilderNet', path: 'v3', out: '+0.00 bps', gas: '1,344,388' },
  { size: '1 USDC / 0.0006 WETH', tx: '0x0102b4853a34b7eb21629737f24d6a24ae3fd4c21c4d806d0baa1a20f97ee612', block: 26493913, builder: 'Titan', path: 'v3', out: '+0.00 bps', gas: '912,354' },
  { size: '1 USDC / 0.0006 WETH', tx: '0xa303c5e41641e3f7e69da4907bf72c8f1a4c10be00c82bdd835f7721484a9a43', block: 26493915, builder: 'Titan', path: 'makers', out: '+7.15 bps', gas: '1,596,424' },
  { size: '1 USDC / 0.0006 WETH', tx: '0x7ccd484360091e22ff1cfd4e73250ace9315d99eb3f7805ea4913d16a580570b', block: 26493916, builder: 'Quasar', path: 'makers', out: '+0.50 bps', gas: '1,562,559' },
  { size: '0.0006 WETH, final hook', tx: '0x218c122fa93a529303f021d5f7db6979789821bce07095dcef9df1f2813bab94', block: 26501773, builder: 'Titan', path: 'v3, gate', out: '+0.00 bps', gas: '300,832' },
]
const BUNDLES: Receipt[] = [
  { size: '0.5948 WETH in (about $1,000)', tx: '0xeec6db0dd4879d90747cc3d955d0fe8365c2c1bc42774ab792ece78e5cc9e856', block: 26494103, builder: 'Titan', path: 'makers', out: '+3.53 bps (998.778 against 998.425 USDC)', gas: '1,681,620' },
  { size: '1,000 USDC in', tx: '0x5c243f2dd21c4abba613e579cec6309e7ced21dbe08a16cfdf7b60b4bdb6e115', block: 26494104, builder: 'Titan', path: 'makers', out: '+5.63 bps (0.595721 against 0.595385 WETH)', gas: '1,674,778' },
  { size: '10,000 USDC in', tx: '0x74c10cc39f6749915e0d79e451b960e97c977dec57b76935d409952d3af6bd42', block: 26495331, builder: 'Titan', path: 'makers', out: '+9.48 bps (5.933831 against 5.928212 WETH)', gas: '1,821,852' },
  { size: '5.8803 WETH in (about $10,000), final hook', tx: '0xac633a64552aec02fc3983e7d23ac15861d6f1d339a88a21b8fa7f16c89085eb', block: 26502249, builder: 'Titan', path: 'makers', out: '+8.35 bps (9,974.996 against 9,966.677 USDC)', gas: '1,939,571' },
  { size: '0.01685828 cbBTC in (about $1,000), USDC/cbBTC pool', tx: '0x1c398e40ef621fd93d9466cebe92f4e0a1df1160bf8d932f445ec6f521285209', block: 26516735, builder: 'Titan', path: 'makers', out: '+40.15 bps (1,000.674 against 996.673 USDC)', gas: '2,399,059' },
]

function ReceiptTable({ rows, first }: { rows: Receipt[]; first: string }) {
  return (
    <div className="overflow-x-auto">
      <table className="w-full text-[12px] min-w-[640px] whitespace-nowrap" style={{ borderCollapse: 'collapse' }}>
        <thead>
          <tr className="label text-left">
            <th className="py-2 pr-3 font-medium">{first}</th>
            <th className="py-2 pr-3 font-medium">Transaction</th>
            <th className="py-2 pr-3 font-medium">Block, builder</th>
            <th className="py-2 pr-3 font-medium">Path</th>
            <th className="py-2 pr-3 font-medium">Output against the v3 quote</th>
            <th className="py-2 font-medium text-right">Gas used</th>
          </tr>
        </thead>
        <tbody>
          {rows.map((r) => (
            <tr key={r.tx} className="border-t border-line align-top">
              <td className="py-2.5 pr-3">{r.size}</td>
              <td className="py-2.5 pr-3"><a className="addr" href={config.etherscan + '/tx/' + r.tx} target="_blank" rel="noreferrer">{r.tx.slice(0, 10)}…{r.tx.slice(-6)}</a></td>
              <td className="py-2.5 pr-3"><a className="addr" href={config.etherscan + '/block/' + r.block} target="_blank" rel="noreferrer">{fmtInt(r.block)}</a>, {r.builder}</td>
              <td className="py-2.5 pr-3">{r.path}</td>
              <td className="py-2.5 pr-3 mono">{r.out}</td>
              <td className="py-2.5 text-right mono">{r.gas}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  )
}

export function ResultsPage() {
  const [data, setData] = useState<Scorecard | null>(null)
  useEffect(() => {
    fetch('./data/scorecard.json').then((r) => (r.ok ? r.json() : Promise.reject(new Error('http ' + r.status)))).then(setData, (e) => console.debug('scorecard', e))
  }, [])

  // A fixed window: nearly every state falls inside ±30 bps, and a few high-gas states (down to about −1,100 bps at $1,000)
  // would otherwise stretch the axis until its labels overlap. Those sit at the edge, with their count.
  const lo = -30
  const hi = 30

  return (
    <section className="mt-8">
      <Reveal>
        <SectionHead title="Results" />
        <p className="mut mt-3 max-w-3xl text-[14px]">
          The hook against the best Uniswap pool, measured on a fork of real block states, and the swaps sent on mainnet.
        </p>
      </Reveal>

      <Reveal className="mt-8">
        <div className="flex items-baseline justify-between gap-3 flex-wrap">
          <h3 className="font-bold text-[22px] tracking-tight">Scorecard</h3>
          <span className="chip chip-cyan">fork of {data ? data.states : 171} real block states</span>
        </div>
        {!data && <div className="min-h-[200px]" />}
        {data && (
          <>
            <p className="mut mt-2 max-w-3xl text-[13px]">
              Blocks {fmtInt(data.firstBlock)} to {fmtInt(data.lastBlock)}, ETH {fmtInt(Math.round(data.ethUsd[0]))} to {fmtInt(Math.round(data.ethUsd[1]))} USD,
              base fee {fmt(data.baseFeeGwei[0], 2)} to {fmt(data.baseFeeGwei[1], 2)} gwei, {fmtInt(data.rows)} swaps, {data.reverted} reverted. Each swap ran through the
              first deployed vault 2.1 hook, with the production gas gate applied afterwards, and through Uniswap v3 0.05%, v3 0.01% and v4’s hookless native
              ETH/USDC pool. The states were taken every few minutes over several days, so they are not independent draws of a market. The difference is in bps of the best alternative’s gross output, and the best alternative is chosen after gas.
              A fork run does not test whether a builder places the makers’ updates in front of a swap.
            </p>

            <div className="card panelpad mt-4">
              <div className="flex items-baseline justify-between gap-3 flex-wrap mb-1">
                <span className="label">After gas at the base fee, bps</span>
                <span className="label">one dot per state</span>
              </div>
              <div className="note mb-3">
                Black line: zero. Amber line: median. Filled dot: the maker path filled in that state. Hollow dot: the hook paid Uniswap v3’s price. Dots beyond ±30 bps sit at the edge, and their count follows the median.
              </div>
              <div className="grid gap-x-8 gap-y-1 md:grid-cols-2">
                {(['usdc_in', 'weth_in'] as const).map((d) => (
                  <div key={d} className="min-w-0">
                    <div className="label mb-2 mt-2">{DIR_LABEL[d]}</div>
                    {data.groups.filter((g) => g.dir === d).map((g) => (
                      <div key={g.usd} className="mb-2">
                        <div className="flex flex-wrap justify-between gap-x-3 text-[12px] mono"><span>{money(g.usd, 0)}</span><span className={tone(g.after.base.median)}>median {sgn(g.after.base.median)} · wins {Math.round(g.after.base.win * 100)}%{outside(g, lo, hi)}</span></div>
                        <Strip g={g} lo={lo} hi={hi} />
                      </div>
                    ))}
                  </div>
                ))}
              </div>
            </div>
          </>
        )}
      </Reveal>

      {data && (
        <Reveal className="mt-10">
          <div className="flex items-baseline justify-between gap-3 flex-wrap">
            <h3 className="font-bold text-[22px] tracking-tight">Gas price</h3>
            <span className="chip chip-cyan">fork of {data.states} real block states</span>
          </div>
          <div className="card panelpad mt-3">
            <div className="label mb-1">Median and share of states where the hook wins, after gas</div>
            <div className="note mb-3">Positive means the hook pays more than the best Uniswap pool. The base fee in these states is {fmt(data.baseFeeGwei[0], 2)} to {fmt(data.baseFeeGwei[1], 2)} gwei.</div>
            <div className="overflow-x-auto">
              <table className="w-full text-[12px] min-w-[640px] whitespace-nowrap" style={{ borderCollapse: 'collapse' }}>
                <thead>
                  <tr className="label text-left">
                    <th className="py-2 pr-3 font-medium">Direction</th>
                    <th className="py-2 pr-3 font-medium">Size</th>
                    <th className="py-2 pr-3 font-medium text-right">Filled</th>
                    <th className="py-2 pr-3 font-medium text-right">Before gas</th>
                    <th className="py-2 pr-3 font-medium text-right">Base fee</th>
                    <th className="py-2 pr-3 font-medium text-right">1 gwei</th>
                    <th className="py-2 font-medium text-right">5 gwei</th>
                  </tr>
                </thead>
                <tbody>
                  {data.groups.map((g) => (
                    <tr key={g.dir + g.usd} className="border-t border-line">
                      <td className="py-2.5 pr-3">{DIR_LABEL[g.dir]}</td>
                      <td className="py-2.5 pr-3 mono">{money(g.usd, 0)}</td>
                      <td className="py-2.5 pr-3 text-right mono">{g.fresh}/{g.states}</td>
                      <td className={'py-2.5 pr-3 text-right mono ' + tone(g.before.median)}>{sgn(g.before.median)}<div className="note">{Math.round(g.before.win * 100)}% win</div></td>
                      {([g.after.base, g.after['1gwei'], g.after['5gwei']] as Stat[]).map((s, i) => (
                        <td key={i} className={'py-2.5 text-right mono ' + (i < 2 ? 'pr-3 ' : '') + tone(s.median)}>{sgn(s.median)}<div className="note">{Math.round(s.win * 100)}% win</div></td>
                      ))}
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
            <div className="note mt-3">
              Best Uniswap pool after gas at the base fee, over all rows: v3 0.05% {Math.round((data.bestAlternativeShare.v3_500 ?? 0) * 100)}%, v3 0.01% {Math.round((data.bestAlternativeShare.v3_100 ?? 0) * 100)}%, v4 native {Math.round((data.bestAlternativeShare.v4_native ?? 0) * 100)}%.
            </div>
          </div>
        </Reveal>
      )}

      <Reveal className="mt-10">
        <PriceBySize />
      </Reveal>

      <Reveal className="mt-10">
        <div className="flex items-baseline justify-between gap-3 flex-wrap">
          <h3 className="font-bold text-[22px] tracking-tight">Mainnet swaps</h3>
          <span className="chip chip-lime">mainnet</span>
        </div>
        <p className="mut mt-2 max-w-3xl text-[13px]">
          Six public-mempool swaps of 1 USDC and 0.0006 WETH in alternation, each with the gas limit a public node returns from eth_estimateGas. All six paid at
          least the v3 quote taken inside the same transaction and none reverted. A swap this small uses more gas than it gains, so it shows the mechanism and no
          economic result. The two that took v3 are the fallback at work: the builder placed two updates seven positions earlier in the first, and none in the second.
          The last row is the final hook, with the production gate: a swap this small skips the makers and takes the v3 quote, at 300,832 gas.
        </p>
        <div className="card panelpad mt-4">
          <div className="label mb-2">Public mempool</div>
          <ReceiptTable rows={PUBLIC} first="Size" />
        </div>
        <p className="mut mt-6 max-w-3xl text-[13px]">
          For realistic sizes, the input was borrowed from the PoolManager inside one unlock and sold back on v3 in the same transaction, reverting unless the first leg
          paid more than the hook's quote of Uniswap. These five are Titan bundles, the first three through the first hook, the fourth through the final one and the last through a USDC/cbBTC pool of the final code, retried each block so that a stale block cost nothing. The round trip lost money in each, so they
          show the price on the first leg and not a profit.
        </p>
        <div className="card panelpad mt-4">
          <div className="label mb-2">Titan bundles</div>
          <ReceiptTable rows={BUNDLES} first="Size" />
          <div className="note mt-3">Round trip, as measured: lost 6.9 bps, 4.8 bps, 5.2 bps, 5.3 bps and 32.0 bps in the five bundles in the order above. In the two $10,000 bundles, the makers’ path beat the best of Uniswap’s three pools by 9.48 bps, about $9.47, and by 8.35 bps, about $8.32. In the USDC/cbBTC bundle, three makers’ updates sat directly before the swap, which filled through Kipseli at 40.15 bps over Uniswap’s best pool for that input, the hookless v4 0.3% pool, about $4.00.</div>
        </div>
      </Reveal>
    </section>
  )
}
