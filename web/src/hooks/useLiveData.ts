import { useCallback, useEffect, useRef, useState } from 'react'
import { client } from '../lib/rpc'
import { config } from '../config'
import { fetchEvents, mergeEvents, latestDetail, type ChainEvents } from '../lib/events'
import { readVaultState, type VaultState } from '../lib/vault'
import { enrichTrades, type TradeRow } from '../lib/trades'
import { fetchRecentBlocks, readVenues, type BlockInfo } from '../lib/blocks'
import { priceSeries, type Kline } from '../lib/binance'
import { loadShowcase, type Showcase } from '../lib/showcase'

export interface Counters {
  attempts: number
  refused: number
  executed: number
  stolenUsd: number
}

export interface LiveData {
  status: 'loading' | 'ready' | 'error'
  refreshing: boolean
  vault: VaultState | null
  events: ChainEvents | null
  trades: TradeRow[]
  blocks: BlockInfo[]
  showcase: Showcase | null
  series: Kline[]
  venues: string[]
  counters: Counters
  latestBlock: bigint
  deployTime: number
  lastUpdate: number
  error: string | null
}

const initial: LiveData = {
  status: 'loading',
  refreshing: false,
  vault: null,
  events: null,
  trades: [],
  blocks: [],
  showcase: null,
  series: [],
  venues: [],
  counters: { attempts: 0, refused: 0, executed: 0, stolenUsd: 0 },
  latestBlock: 0n,
  deployTime: 0,
  lastUpdate: 0,
  error: null,
}

export function computeCounters(events: ChainEvents | null, price: number): Counters {
  if (!events) return { attempts: 0, refused: 0, executed: 0, stolenUsd: 0 }
  const executed = events.rebalanced.length
  const refused = events.refused.length
  const depositRecipients = new Set(events.deposited.map((l) => (l.args as unknown as { recipient: string }).recipient.toLowerCase()))
  let stolenUsd = 0
  for (const w of events.withdrawn) {
    const a = w.args as unknown as { recipient: string; amount0: bigint; amount1: bigint }
    if (!depositRecipients.has(a.recipient.toLowerCase())) {
      stolenUsd += Number(a.amount0) / 1e6 + (Number(a.amount1) / 1e18) * price
    }
  }
  return { attempts: executed + refused, refused, executed, stolenUsd }
}

export function useLiveData() {
  const [state, setState] = useState<LiveData>(initial)
  const eventsRef = useRef<ChainEvents | null>(null)
  const tradeCache = useRef<Map<string, TradeRow>>(new Map())
  const deployTimeRef = useRef<number>(0)
  const busyRef = useRef(false)
  const mountedRef = useRef(true)

  const enrichNew = useCallback(async (events: ChainEvents) => {
    const cached = tradeCache.current
    const newSwaps = events.swaps.filter((s) => !cached.has(s.transactionHash))
    if (newSwaps.length) {
      try {
        const rows = await enrichTrades(newSwaps)
        for (const r of rows) cached.set(r.txHash, r)
      } catch {
        /* keep whatever we have */
      }
    }
    const seen = new Set<string>()
    const out: TradeRow[] = []
    for (const s of events.swaps) {
      if (seen.has(s.transactionHash)) continue
      seen.add(s.transactionHash)
      const r = cached.get(s.transactionHash)
      if (r) out.push(r)
    }
    return out.sort((a, b) => Number(a.block - b.block))
  }, [])

  const loadFull = useCallback(async () => {
    try {
      const [showcase, venues] = await Promise.all([loadShowcase(), readVenues()])
      const latest = await client.getBlockNumber()
      const events = await fetchEvents(config.deployBlock, latest)
      eventsRef.current = events
      const vault = await readVaultState(latestDetail(events))
      const [blocks, trades] = await Promise.all([fetchRecentBlocks(10), enrichNew(events)])
      if (!deployTimeRef.current) {
        try {
          const db = await client.getBlock({ blockNumber: config.deployBlock })
          deployTimeRef.current = Number(db.timestamp) * 1000
        } catch {
          deployTimeRef.current = Date.now() - 6 * 3600_000
        }
      }
      const series = await priceSeries(deployTimeRef.current, Date.now())
      if (!mountedRef.current) return
      setState({
        status: 'ready',
        refreshing: false,
        vault,
        events,
        trades,
        blocks,
        showcase,
        series,
        venues,
        counters: computeCounters(events, vault.price),
        latestBlock: latest,
        deployTime: deployTimeRef.current,
        lastUpdate: Date.now(),
        error: null,
      })
    } catch (e) {
      if (!mountedRef.current) return
      setState((s) => ({ ...s, status: s.events ? 'ready' : 'error', error: (e as Error).message ?? 'RPC unavailable' }))
    }
  }, [enrichNew])

  const refresh = useCallback(async () => {
    if (busyRef.current) return
    busyRef.current = true
    setState((s) => ({ ...s, refreshing: true }))
    try {
      const latest = await client.getBlockNumber()
      const base = eventsRef.current
      let events: ChainEvents
      if (base && latest > base.toBlock) {
        const inc = await fetchEvents(base.toBlock + 1n, latest)
        events = mergeEvents(base, inc)
      } else if (base) {
        events = { ...base, toBlock: latest }
      } else {
        events = await fetchEvents(config.deployBlock, latest)
      }
      eventsRef.current = events
      const vault = await readVaultState(latestDetail(events))
      const [blocks, trades, series] = await Promise.all([
        fetchRecentBlocks(10),
        enrichNew(events),
        priceSeries(deployTimeRef.current || Date.now() - 6 * 3600_000, Date.now()),
      ])
      if (!mountedRef.current) return
      setState((s) => ({
        ...s,
        status: 'ready',
        refreshing: false,
        vault,
        events,
        trades,
        blocks,
        series,
        counters: computeCounters(events, vault.price),
        latestBlock: latest,
        lastUpdate: Date.now(),
        error: null,
      }))
    } catch (e) {
      if (!mountedRef.current) return
      setState((s) => ({ ...s, refreshing: false, error: (e as Error).message ?? 'refresh failed' }))
    } finally {
      busyRef.current = false
    }
  }, [enrichNew])

  useEffect(() => {
    mountedRef.current = true
    loadFull()
    const id = setInterval(refresh, config.refreshMs)
    return () => {
      mountedRef.current = false
      clearInterval(id)
    }
  }, [loadFull, refresh])

  return { ...state, refresh }
}
