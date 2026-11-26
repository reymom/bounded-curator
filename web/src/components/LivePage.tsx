import { useEffect, useRef, useState } from 'react'
import { config, VAULT_2_1_HOOK } from '../config'
import { liveRound, SIZES_USD, EXTRA_GAS, type LiveRound, type LiveRow } from '../lib/liveQuote'
import { fmt, fmtInt, money, shortAddr } from '../lib/format'
import { Reveal, SectionHead } from './ui'

const REFRESH_MS = 12_000
const MAX_BACKOFF_MS = 60_000

const median = (xs: number[]): number | null => {
  if (!xs.length) return null
  const s = [...xs].sort((a, b) => a - b)
  const m = s.length >> 1
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2
}
const sgn = (v: number, d = 1) => (v >= 0 ? '+' : '−') + fmt(Math.abs(v), d)
const signUsd = (v: number) => (v >= 0 ? '+' : '') + money(v)
const tone = (v: number | null) => (v === null ? '' : v >= 0 ? 'c-lime' : 'c-red')
const key = (r: { dir: string; usd: number }) => r.dir + ':' + r.usd
const fmtOut = (r: LiveRow, raw: bigint | null) =>
  raw === null ? '—' : r.dir === 'usdc' ? fmt(Number(raw) / 1e18, 6) + ' WETH' : fmt(Number(raw) / 1e6, 2) + ' USDC'

export function LivePage() {
  const [round, setRound] = useState<LiveRound | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const [refreshes, setRefreshes] = useState(0)
  const [tally, setTally] = useState<Record<string, number[]>>({})
  const [retryIn, setRetryIn] = useState<number | null>(null)
  const fails = useRef(0)

  useEffect(() => {
    let stop = false
    let timer: ReturnType<typeof setTimeout> | undefined
    const run = async () => {
      if (stop) return
      if (document.hidden) { timer = setTimeout(run, 2000); return }
      const started = Date.now()
      setBusy(true)
      try {
        const r = await liveRound(config.rpc)
        if (stop) return
        fails.current = 0
        setRound(r)
        setError(null)
        setRetryIn(null)
        setRefreshes((n) => n + 1)
        setTally((t) => {
          const next = { ...t }
          for (const row of r.rows) if (row.afterBps !== null) next[key(row)] = [...(next[key(row)] ?? []), row.afterBps]
          return next
        })
      } catch (e) {
        if (stop) return
        fails.current += 1
        setError((e as Error).message.slice(0, 160))
      } finally {
        if (!stop) setBusy(false)
      }
      if (stop) return
      const delay = fails.current ? Math.min(MAX_BACKOFF_MS, REFRESH_MS * 2 ** (fails.current - 1)) : Math.max(REFRESH_MS - (Date.now() - started), 1000)
      if (fails.current) setRetryIn(Math.round(delay / 1000))
      timer = setTimeout(run, delay)
    }
    run()
    return () => { stop = true; if (timer) clearTimeout(timer) }
  }, [])

  const noMakers = round !== null && round.rows.every((r) => r.makers === null)

  return (
    <section className="mt-6">
      <Reveal>
        <SectionHead num="08" eyebrow="Live" title="The makers against Uniswap’s best pool, now"
          badge={<span className="badge">{busy ? <span className="c-amber">refreshing…</span> : round ? <>block <span className="c-cyan">{String(round.head)}</span></> : 'loading'}</span>} />
        <p className="mut mt-3 max-w-3xl text-[13.5px]">
          These are quotes under the state Titan expects for the next block, not fills. A swap gets the makers’ price only when the block builder places the
          makers’ updates in front of it, which Titan, Quasar and BuilderNet did in the tests. Otherwise the pool pays Uniswap v3’s price. Quotes are
          read from Ethereum mainnet in your browser; the makers’ state comes from Titan’s public endpoint. Source of every number on this page: simulation
          on the current chain state.
        </p>
      </Reveal>

      {error && (
        <div className="note c-amber mt-4">
          {round ? 'Last refresh failed (' + error + '). Showing the last good result, block ' + String(round.head) + '.' : 'Could not read mainnet: ' + error + '.'}
          {retryIn !== null ? ' Retrying in ' + retryIn + ' s.' : ''}
        </div>
      )}

      {round && (
        <div className="card panelpad mt-5">
          <div className="grid gap-1 sm:grid-cols-2 sm:gap-x-10">
            <div className="limit"><span>Quoted on the parent of block</span><b>{round.target ? fmtInt(round.target) : '—'}</b></div>
            <div className="limit"><span>Chain head</span><b>{fmtInt(round.head)}</b></div>
            <div className="limit"><span>Makers in Titan’s state</span><b>{round.makerNames.length ? round.makerNames.length + ' (' + round.makerNames.join(', ') + ')' : 'none'}</b></div>
            <div className="limit"><span>Base fee / gas price used</span><b>{fmt(Number(round.baseFee) / 1e9, 4)} / {fmt(Number(round.gasPrice) / 1e9, 4)} gwei</b></div>
            <div className="limit"><span>ETH at v3 0.05% spot</span><b>{money(round.ethUsd)}</b></div>
            <div className="limit"><span>Hook</span><a className="addr" href={config.etherscan + '/address/' + VAULT_2_1_HOOK} target="_blank" rel="noreferrer">{shortAddr(VAULT_2_1_HOOK)}</a></div>
          </div>
          {(round.titanError || noMakers) && (
            <div className="note c-amber mt-3">
              {round.titanError
                ? 'Titan returned no state for the coming block (' + round.titanError.slice(0, 120) + '), so there is no maker quote. The pool then pays Uniswap v3’s price.'
                : 'The quote under Titan’s state failed for every row, so the makers’ path has no price this round. The pool then pays Uniswap v3’s price.'}
            </div>
          )}
        </div>
      )}

      {!round && !error && <div className="mut text-[12.5px] mt-5">Loading quotes…</div>}

      {round && (['usdc', 'weth'] as const).map((dir) => (
        <div key={dir} className="card panelpad mt-5 min-w-0">
          <div className="label mb-3">{dir === 'usdc' ? 'USDC in, WETH out' : 'WETH in, USDC out'}</div>
          <div className="overflow-x-auto">
            <table className="w-full text-[12px] min-w-[860px]" style={{ borderCollapse: 'collapse' }}>
              <thead>
                <tr className="label text-left">
                  <th className="py-2 pr-3 font-medium">Size</th>
                  <th className="py-2 pr-3 font-medium">Best Uniswap pool</th>
                  <th className="py-2 pr-3 font-medium text-right">Uniswap output</th>
                  <th className="py-2 pr-3 font-medium text-right">Makers’ path</th>
                  <th className="py-2 pr-3 font-medium text-right">Before gas</th>
                  <th className="py-2 pr-3 font-medium text-right">After gas</th>
                  <th className="py-2 font-medium text-right">Gate tries makers</th>
                </tr>
              </thead>
              <tbody>
                {round.rows.filter((r) => r.dir === dir).map((r) => (
                  <tr key={key(r)} className="border-t border-line align-top">
                    <td className="py-2.5 pr-3 mono">{money(r.usd, 0)}<div className="note">{r.dir === 'usdc' ? fmt(Number(r.amountIn) / 1e6, 0) + ' USDC' : fmt(Number(r.amountIn) / 1e18, 4) + ' WETH'}</div></td>
                    <td className="py-2.5 pr-3">{r.best?.name ?? '—'}</td>
                    <td className="py-2.5 pr-3 text-right mono">{fmtOut(r, r.best?.out ?? null)}</td>
                    <td className="py-2.5 pr-3 text-right mono">
                      {fmtOut(r, r.makers)}
                      {r.makers === null && <div className="note c-amber whitespace-normal">{(r.makersErr ?? 'no quote').slice(0, 80)}</div>}
                    </td>
                    <td className={'py-2.5 pr-3 text-right mono ' + tone(r.bps)}>
                      {r.bps === null ? '—' : sgn(r.bps) + ' bps'}
                      {r.diffUsd !== null && <div className="note">{signUsd(r.diffUsd)}</div>}
                    </td>
                    <td className={'py-2.5 pr-3 text-right mono ' + tone(r.afterBps)}>
                      {r.afterBps === null ? '—' : sgn(r.afterBps) + ' bps'}
                      {r.afterUsd !== null && <div className="note">{signUsd(r.afterUsd)}</div>}
                    </td>
                    <td className={'py-2.5 text-right mono ' + (r.gate ? 'c-lime' : 'mut')}>{r.gate ? 'yes' : 'no'}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      ))}

      {round && (
        <p className="note mt-3 max-w-3xl">
          After gas subtracts the extra gas of the maker attempt, {fmtInt(EXTRA_GAS)} gas (mainnet: a maker fill uses about 1.6 to 1.8M against about 0.15M for a
          direct v3 swap), at the latest base fee plus 0.05 gwei, priced at the v3 spot: {money(round.rows[0]?.extraGasUsd ?? 0, 3)} now. The best Uniswap pool is the
          one with the largest output among v3 0.05%, v3 0.01% and v4’s hookless native ETH/USDC pool, without state overrides. WETH sizes are the dollar size at the v3
          spot. The gate column is the production rule: notional in ETH × 4 / 10,000 ≥ 1,300,000 × gas price.
        </p>
      )}

      <Reveal className="mt-8">
        <div className="card panelpad">
          <div className="flex items-baseline justify-between gap-3 flex-wrap mb-1">
            <span className="label">Session tally</span>
            <span className="label">{refreshes} {refreshes === 1 ? 'refresh' : 'refreshes'} since this page was opened</span>
          </div>
          <div className="note mb-3">Median after-gas difference over the refreshes of this session, quotes under Titan’s state (simulation). Resets when the page is closed.</div>
          <div className="overflow-x-auto">
            <table className="w-full text-[12px] min-w-[420px]" style={{ borderCollapse: 'collapse' }}>
              <thead>
                <tr className="label text-left"><th className="py-2 pr-3 font-medium">Direction</th>{SIZES_USD.map((s) => <th key={s} className="py-2 pr-3 font-medium text-right">{money(s, 0)}</th>)}</tr>
              </thead>
              <tbody>
                {(['usdc', 'weth'] as const).map((d) => (
                  <tr key={d} className="border-t border-line">
                    <td className="py-2.5 pr-3">{d === 'usdc' ? 'USDC in, WETH out' : 'WETH in, USDC out'}</td>
                    {SIZES_USD.map((s) => {
                      const xs = tally[d + ':' + s] ?? []
                      const m = median(xs)
                      return <td key={s} className={'py-2.5 pr-3 text-right mono ' + tone(m)}>{m === null ? '—' : sgn(m) + ' bps'}<div className="note">n = {xs.length}</div></td>
                    })}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      </Reveal>
    </section>
  )
}
