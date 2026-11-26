import { useLiveQuotes } from '../hooks/useLiveQuotes'
import { fmt, money } from '../lib/format'
import { SIZES_USD } from '../lib/liveQuote'
import type { SnapRow } from '../lib/snapshot'
import { Source } from './ui'

const sgn = (v: number, d = 1) => (v >= 0 ? '+' : '−') + fmt(Math.abs(v), d)
const tone = (v: number | null) => (v === null ? 'mut' : v >= 0 ? 'c-lime' : 'c-red')

function Cell({ row }: { row: SnapRow | undefined }) {
  if (!row || row.afterBps === null) return <td className="py-3 pr-2 sm:pr-4 text-right mono mut">no quote</td>
  return (
    <td className={'py-3 pr-2 sm:pr-4 text-right mono ' + tone(row.afterBps)}>
      <div className="text-[13px] sm:text-[15px]">{sgn(row.afterBps)} bps</div>
      <div className="note">{row.afterUsd !== null ? (row.afterUsd >= 0 ? '+' : '−') + money(Math.abs(row.afterUsd)) : ''}{row.gate ? '' : ' · gate: Uniswap'}</div>
    </td>
  )
}

// The makers against Uniswap's best pool at three sizes, after gas, simulated under Titan's state for the next block.
export function LiveStrip() {
  const { snap, live } = useLiveQuotes()
  return (
    <div className="card panelpad">
      <div className="flex items-baseline justify-between gap-3 flex-wrap mb-1">
        <span className="label">Makers against Uniswap’s best pool, after gas</span>
        <Source live={live} block={snap?.block ?? null} />
      </div>
      <div className="note mb-3">Simulation under the state Titan expects for the next block. Positive means the hook pays more.</div>
      {!snap ? <div className="min-h-[120px]" /> : (
        <div className="overflow-x-auto">
          <table className="w-full text-[12px] min-w-[330px]" style={{ borderCollapse: 'collapse' }}>
            <thead>
              <tr className="label text-left">
                <th className="py-2 pr-4 font-medium">Input</th>
                {SIZES_USD.map((s) => <th key={s} className="py-2 pr-2 sm:pr-4 font-medium text-right">{money(s, 0)}</th>)}
              </tr>
            </thead>
            <tbody>
              {(['usdc', 'weth'] as const).map((d) => (
                <tr key={d} className="border-t border-line">
                  <td className="py-3 pr-2 sm:pr-4 whitespace-nowrap">{d === 'usdc' ? 'USDC in' : 'WETH in'}</td>
                  {SIZES_USD.map((s) => <Cell key={s} row={snap.rows.find((r) => r.dir === d && r.usd === s)} />)}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </div>
  )
}
