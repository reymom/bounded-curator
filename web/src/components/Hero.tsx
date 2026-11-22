import { useMemo, useState } from 'react'
import { config } from '../config'
import { fmt, fmtInt, money } from '../lib/format'
import type { VaultState } from '../lib/vault'
import type { ChainEvents, ELog } from '../lib/events'
import type { Counters } from '../hooks/useLiveData'
import { Spark } from './ui'

function cumulative(logs: ELog[]): number[] {
  const sorted = [...logs].sort((a, b) => Number(a.blockNumber - b.blockNumber))
  const out = [0]
  sorted.forEach((_, i) => out.push(i + 1))
  return out
}

export function Hero({ vault, events, counters, ready }: { vault: VaultState | null; events: ChainEvents | null; counters: Counters; ready: boolean }) {
  const [copied, setCopied] = useState(false)
  const copy = async () => {
    try { await navigator.clipboard.writeText(config.curatorKey) } catch { /* clipboard unavailable */ }
    setCopied(true)
    setTimeout(() => setCopied(false), 1600)
  }

  const sparks = useMemo(() => {
    if (!events) return { attempts: [0, 0], refused: [0, 0], executed: [0, 0] }
    const both = [...events.rebalanced, ...events.refused]
    return { attempts: cumulative(both), refused: cumulative(events.refused), executed: cumulative(events.rebalanced) }
  }, [events])

  const num = (v: number | string) => (ready ? v : '…')

  return (
    <section id="top" className="pt-8 sm:pt-12">
      <div className="grid lg:grid-cols-[1.12fr_1fr] gap-4 items-stretch">
        {/* hero main */}
        <div className="card relative p-6 sm:p-8" style={{ background: 'linear-gradient(108deg, var(--panel) 40%, transparent), linear-gradient(0deg, transparent 95%, color-mix(in srgb, var(--line) 40%, transparent) 95%), linear-gradient(90deg, transparent 95%, color-mix(in srgb, var(--line) 40%, transparent) 95%), var(--panel)', backgroundSize: 'auto, 22px 22px, 22px 22px' }}>
          <div className="eyebrow">Uniswap v4 vault · Ethereum mainnet</div>
          <h1 className="font-extrabold tracking-[-0.04em] leading-[1.0] text-[46px] sm:text-[64px] xl:text-[72px] mt-4 mb-3">
            Bounded Curator
          </h1>
          <p className="mut text-[15px] leading-relaxed max-w-[420px]">
            LPs deposit USDC and WETH into one Uniswap v4 position. A curator moves the position by signing intents. The hook checks each intent against the price that professional market makers quote in the same block, and refuses it when it is outside fixed limits. <span className="text-ink">The curator’s private key will be published on this page.</span>
          </p>

          <div className="keybox p-4 mt-6">
            <div className="flex items-center justify-between gap-3 flex-wrap">
              <span className="label !text-amber">Curator key <span className="c-cyan">/ published at launch</span></span>
              <button className="small" onClick={copy}>{copied ? '✓ copied' : '▢ copy'}</button>
            </div>
            <code className="block text-[11px] mut mt-2 leading-relaxed">{config.curatorKey}</code>
            <div className="note mt-2">placeholder key — the real one goes live with the vault</div>
          </div>

          <div className="mt-4 text-[12.5px] mut">
            <span className="c-lime mono">⌑</span> Public-key vault: at least 6 hours between rebalances, so the key can cost the vault at most 0.8% a day.
          </div>
          <div className="note mt-2">↗ LPs withdraw in any block. No permission, no signature.</div>

          <div className="flex flex-wrap gap-3 mt-6">
            <a href="#/try" className="btn btn-hot">Open the console</a>
            <a href="#/oct-29" className="btn">29 October replay</a>
          </div>
        </div>

        {/* stats */}
        <div className="grid grid-cols-2 grid-rows-[1fr_1fr_auto] gap-3">
          <div className="card metric">
            <div className="label">Attempts</div>
            <div className="number">{num(fmtInt(counters.attempts))}</div>
            <Spark values={sparks.attempts} color="var(--cyan)" />
          </div>
          <div className="card metric">
            <div className="label">Refused</div>
            <div className="number c-red">{num(fmtInt(counters.refused))}</div>
            <Spark values={sparks.refused} color="var(--red)" />
          </div>
          <div className="card metric">
            <div className="label">Executed</div>
            <div className="number c-lime">{num(fmtInt(counters.executed))}</div>
            <Spark values={sparks.executed} color="var(--lime)" />
          </div>
          <div className="card metric" style={{ borderColor: 'var(--lime)' }}
            title="USD value of any Withdrawn paid to a recipient that never appears as a Deposited recipient. There is none.">
            <div className="label">Stolen</div>
            <div className="number c-lime">{num(money(counters.stolenUsd))}</div>
            <Spark values={[0, 0]} color="var(--lime)" />
          </div>
          <div className="card col-span-2 px-4 py-3 flex items-center justify-between gap-3 flex-wrap">
            <div>
              <div className="label">Vault value · live</div>
              <div className="mono text-[13px] mt-1">
                {vault ? (<><b>{fmt(vault.usdc)}</b> <span className="mut text-[11px]">USDC</span> <span className="dim">+</span> <b>{fmt(vault.weth, 6)}</b> <span className="mut text-[11px]">WETH</span></>) : '…'}
              </div>
            </div>
            <div className="text-right">
              <div className="mono font-semibold text-[24px] c-cyan">{vault ? '≈ ' + money(vault.valueUsd, 0) : '…'}</div>
              <div className="note">position + idle, at the pool price</div>
            </div>
          </div>
        </div>
      </div>
    </section>
  )
}
