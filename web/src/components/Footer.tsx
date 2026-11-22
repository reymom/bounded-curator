import { config } from '../config'
import { money } from '../lib/format'
import type { Counters } from '../hooks/useLiveData'

const CONTRACTS: Array<[string, string]> = [
  ['Hook', config.hook],
  ['Helper', config.helper],
  ['Price reference', config.priceReference],
]

export function Footer({ counters }: { counters: Counters }) {
  return (
    <footer className="border-t border-line mt-6 py-10" style={{ background: 'var(--sub)' }}>
      <div className="wrap grid lg:grid-cols-2 gap-10">
        <div>
          <div className="label mb-4">On-chain · Ethereum mainnet</div>
          <div className="space-y-3">
            {CONTRACTS.map(([name, addr]) => (
              <div key={name}>
                <div className="mono text-[10.5px] dim mb-0.5 uppercase">{name}</div>
                <a className="addr" target="_blank" rel="noopener" href={config.etherscan + '/address/' + addr}>{addr} ↗</a>
              </div>
            ))}
            <div>
              <div className="mono text-[10.5px] dim mb-0.5 uppercase">Pool ID</div>
              <span className="addr" style={{ color: 'var(--mut)' }}>{config.poolId}</span>
            </div>
          </div>
          <div className="mt-6 flex gap-3 flex-wrap">
            <a className="btn" target="_blank" rel="noopener" href={config.github}>GitHub ↗</a>
          </div>
        </div>
        <div>
          <div className="label mb-4">The vault</div>
          <div className="space-y-4 text-[13.5px] leading-relaxed mut">
            <p>A Uniswap v4 vault on Ethereum mainnet. The hook checks every curator move against the price market makers quote in the same block, and refuses it when it is outside fixed limits.</p>
            <p>LPs withdraw in any block. No permission, no signature.</p>
          </div>
          <div className="mt-8 pt-5 border-t border-line flex flex-wrap items-center justify-between gap-3">
            <span className="mono text-[10.5px] dim">BOUNDED CURATOR · Uniswap Foundation × Atrium Academy hackathon · 2026</span>
            <span className="mono text-[10.5px] c-lime">stolen to date: {money(counters.stolenUsd)}</span>
          </div>
        </div>
      </div>
    </footer>
  )
}
