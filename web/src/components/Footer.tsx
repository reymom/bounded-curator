import { config } from '../config'

const CONTRACTS: Array<[string, string]> = [
  ['Hook', config.hook],
  ['Reference', config.referenceContract],
]

export function Footer() {
  return (
    <footer className="border-t border-line mt-10 py-9" style={{ background: 'var(--sub)' }}>
      <div className="wrap flex flex-wrap gap-x-12 gap-y-6 items-start justify-between">
        <div className="space-y-3">
          {CONTRACTS.map(([name, addr]) => (
            <div key={name}>
              <div className="mono text-[10.5px] dim mb-0.5 uppercase">{name}</div>
              <a className="addr" target="_blank" rel="noopener" href={config.etherscan + '/address/' + addr}>{addr}</a>
            </div>
          ))}
        </div>
        <div className="flex flex-col gap-3 items-start">
          <a className="btn" target="_blank" rel="noopener" href={config.github}>GitHub</a>
          <span className="mono text-[10.5px] dim">UHI11 Hookathon, project HK-UHI11-1277</span>
        </div>
      </div>
    </footer>
  )
}
