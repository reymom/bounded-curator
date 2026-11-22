import { useState } from 'react'
import { config } from '../config'
import { fmt, fmtInt, money, signedBps, EM } from '../lib/format'
import { tradeTotals, type TradeRow } from '../lib/trades'
import type { VaultState } from '../lib/vault'
import type { Showcase } from '../lib/showcase'
import type { Counters } from '../hooks/useLiveData'
import { SectionHead, Reveal, Loading } from './ui'

export function TradesSection({ trades, vault, showcase, counters, ready }: { trades: TradeRow[]; vault: VaultState | null; showcase: Showcase | null; counters: Counters; ready: boolean }) {
  const [scaled, setScaled] = useState(false)
  const base = vault?.valueUsd ?? 40
  const factor = base > 0 ? 1_000_000 / base : 25000
  const scale = scaled ? factor : 1
  const d = scaled ? 2 : 5
  const totals = tradeTotals(trades)
  const extCount = trades.filter((t) => !t.isOwn).length
  const worst = trades.filter((t) => !t.isOwn && t.lpUsd != null).sort((a, b) => (a.lpUsd ?? 0) - (b.lpUsd ?? 0))[0]
  const mainPool = showcase?.mainPool

  return (
    <Reveal id="trades" className="card panelpad mt-4">
      <SectionHead num="04" eyebrow="routes · adverse selection" title={<>Who trades with the vault<span className="c-cyan">.</span></>} badge={<span className="badge">fee 0.05%</span>} />
      <p className="text-[17px] sm:text-[20px] font-medium leading-snug max-w-3xl mt-3">
        Aggregators routed <span className="c-amber mono">{ready ? extCount : '…'}</span> {extCount === 1 ? 'trade' : 'trades'} through the vault in its first five hours. In each one the LPs lost more to the stale price than they earned in fees.
      </p>
      <p className="mut text-[13.5px] leading-relaxed max-w-2xl mt-2">
        Each row is a swap on the vault’s pool, the route it came through, and its price against Binance’s price in the same minute. Pool fee 0.05%.
      </p>

      <div className="grid sm:grid-cols-2 gap-3 mt-5">
        <div className="subcard p-4" style={{ borderColor: 'var(--lime)' }}>
          <div className="label mb-2">Stolen with the curator’s key</div>
          <div className="mono font-semibold text-[28px] c-lime">{money(counters.stolenUsd)}</div>
          <div className="note mt-1">No funds have left the vault except to depositors.</div>
        </div>
        <div className="subcard p-4" style={{ borderColor: 'var(--red)' }}>
          <div className="label mb-2">Taken by the stale price</div>
          <div className="mono font-semibold text-[28px] c-red">{totals.givenUp != null ? money(totals.givenUp * scale, d) : EM}</div>
          <div className="note mt-1">value given up in trades at the pool’s old price{scaled ? ' · scale-up' : ''}</div>
        </div>
      </div>

      <div className="flex items-center gap-2 mt-5 mb-3 flex-wrap">
        <span className="label mr-1">Show amounts:</span>
        <button className={'preset ' + (!scaled ? 'on' : '')} onClick={() => setScaled(false)}>actual · {money(base, 0)} vault</button>
        <button className={'preset ' + (scaled ? 'on' : '')} onClick={() => setScaled(true)}>per $1M of liquidity · scale-up</button>
      </div>

      <div className="subcard overflow-x-auto">
        {!ready ? <Loading label="reading swaps and routes" /> : (
          <table className="tt">
            <thead><tr><th>Block</th><th>Came through</th><th>Trade</th><th>Price</th><th>Market</th><th>Off</th><th>LPs’ result incl. fee</th></tr></thead>
            <tbody>
              {trades.length === 0 && <tr><td colSpan={7} className="mut !text-left">no swaps yet</td></tr>}
              {trades.map((t) => (
                <tr key={t.txHash} style={t.isOwn ? { opacity: 0.55 } : undefined}>
                  <td className="c-cyan"><a className="addr" href={config.etherscan + '/block/' + t.block.toString()} target="_blank" rel="noopener">{fmtInt(t.block)}</a></td>
                  <td style={{ fontFamily: 'var(--font-sans)' }} className={t.isOwn ? 'dim' : ''}>{t.route}</td>
                  <td className="mut">{t.side === 'sell' ? 'sold' : 'bought'} {fmt(t.weth, 6)} WETH for {fmt(t.usdc, 4)} USDC</td>
                  <td>{fmt(t.price)}</td>
                  <td className="mut">{t.market != null ? fmt(t.market) : EM}</td>
                  <td className={t.offBps != null ? (t.offBps > 0 ? 'c-amber' : 'c-red') : 'dim'}>{t.offBps != null ? signedBps(t.offBps) : EM}</td>
                  <td className={t.lpUsd != null ? (t.lpUsd < 0 ? 'c-red' : 'c-lime') : 'dim'}>{t.lpUsd != null ? money(t.lpUsd * scale, d) : EM}</td>
                </tr>
              ))}
            </tbody>
          </table>
        )}
      </div>

      <div className="grid sm:grid-cols-3 gap-3 mt-4">
        <div className="subcard p-4"><div className="label mb-2">Fees earned</div><div className="mono font-semibold text-[24px] c-lime">{money(totals.fees * scale, d)}</div></div>
        <div className="subcard p-4"><div className="label mb-2">Value given up · stale price</div><div className="mono font-semibold text-[24px] c-red">{totals.givenUp != null ? money(totals.givenUp * scale, d) : EM}</div></div>
        <div className="subcard p-4" style={{ borderColor: 'var(--red)' }}><div className="label mb-2">LPs’ result</div><div className="mono font-semibold text-[24px] c-red">{totals.lp != null ? money(totals.lp * scale, d) : EM}</div></div>
      </div>
      {scaled && <div className="note mt-2">scale-up: measured amounts × {fmtInt(Math.round(factor))} ({money(base, 0)} → $1M), linear illustration — not a measurement</div>}
      <div className="note mt-2">the vault’s own rebalance trade-back is shown greyed and excluded from the totals · market price: Binance ETHUSDC at the block’s minute</div>

      {mainPool && (
        <div className="term p-4 mt-4 text-[12.5px]">
          <span className="c-amber">Uniswap’s main ETH/USDC pool:</span> LPs lose about <span className="c-red mono">{money(mainPool.lpNetLossUsdPerDay, 0)}</span> a day the same way. <span className="dim">{mainPool.method}.</span>
        </div>
      )}

      <div className="subcard p-5 mt-6">
        <div className="label mb-2">Why the LPs lost on these trades</div>
        <p className="mut text-[13px] leading-relaxed max-w-3xl">A concentrated position is a standing limit order. When the market moves and the vault has not rebalanced, the pool’s price is stale, and routers send trades to it while it is better than the market’s. The 0.05% fee is smaller than the gap those trades take.</p>
        {worst && (
          <div className="mt-4 subcard p-3.5 mono text-[11.5px] leading-relaxed">
            <div className="dim">// worst row, block {fmtInt(worst.block)}</div>
            <div>market moved to <span className="c-cyan">{worst.market != null ? fmt(worst.market) : EM}</span></div>
            <div>pool still quoted <span className="c-amber">{fmt(worst.price)}</span> <span className="dim">({worst.offBps != null ? signedBps(worst.offBps) : EM})</span></div>
            <div>{worst.route} {worst.side === 'sell' ? 'sold WETH' : 'bought WETH'}</div>
            <div className="c-red">LPs’ result: {worst.lpUsd != null ? money(worst.lpUsd * scale, d) : EM}</div>
          </div>
        )}
      </div>
    </Reveal>
  )
}
