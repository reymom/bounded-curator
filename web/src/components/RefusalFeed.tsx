import { useMemo } from 'react'
import { fmtInt } from '../lib/format'
import { reasonInfo } from '../lib/reasons'
import type { ChainEvents } from '../lib/events'

export function RefusalFeed({ events, ready }: { events: ChainEvents | null; ready: boolean }) {
  const feed = useMemo(() => {
    if (!events) return []
    return [...events.refused].sort((a, b) => Number(b.blockNumber - a.blockNumber)).slice(0, 6)
  }, [events])

  return (
    <div className="term p-4 mt-4">
      <div className="label mb-2">live refusal feed · on-chain Refused events</div>
      {feed.length === 0 ? (
        <div className="mut">
          <span className="c-lime">›</span> {ready ? 'No refusals on chain yet.' : 'listening for Refused events'} <span className="blink" />
        </div>
      ) : (
        feed.map((l) => {
          const a = l.args as unknown as { reason: number; intentHash: string }
          const info = reasonInfo(Number(a.reason))
          return (
            <div key={l.transactionHash + l.logIndex} className="mut">
              <span className="c-red">✗</span> block {fmtInt(l.blockNumber)} refused — {info.plain.toLowerCase()} <span className="dim">({info.name})</span>
            </div>
          )
        })
      )}
    </div>
  )
}
