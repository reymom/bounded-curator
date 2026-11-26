import { useEffect, useState } from 'react'
import { liveRound } from '../lib/liveQuote'
import { loadSnapshot, toSnapshot, type Snapshot } from '../lib/snapshot'

export type LiveView = { snap: Snapshot | null; live: boolean }

const REFRESH_MS = 15_000
const MAX_BACKOFF_MS = 90_000

// Live quotes when the RPCs and Titan answer, the committed snapshot otherwise. Errors go to the console only.
export function useLiveQuotes(): LiveView {
  const [view, setView] = useState<LiveView>({ snap: null, live: false })

  useEffect(() => {
    let stop = false
    let timer: ReturnType<typeof setTimeout> | undefined
    let fails = 0
    loadSnapshot().then((s) => { if (!stop && s) setView((v) => (v.snap ? v : { snap: s, live: false })) })
    const run = async () => {
      if (stop) return
      if (document.hidden) { timer = setTimeout(run, 2_000); return }
      try {
        const r = await liveRound()
        if (stop) return
        fails = 0
        setView({ snap: toSnapshot(r), live: true })
      } catch (e) {
        if (stop) return
        fails += 1
        console.debug('live quotes failed', (e as Error).message)
        const s = await loadSnapshot()
        if (!stop) setView((v) => (v.live && fails < 3 ? v : { snap: s ?? v.snap, live: false }))
      }
      if (!stop) timer = setTimeout(run, Math.min(MAX_BACKOFF_MS, REFRESH_MS * 2 ** fails))
    }
    run()
    return () => { stop = true; if (timer) clearTimeout(timer) }
  }, [])

  return view
}
