import { config } from '../config'

export interface Kline {
  time: number // open time, ms
  open: number
  close: number
  mid: number
}

const minuteCache = new Map<number, number | null>()
const seriesCache = new Map<string, Kline[]>()

function parseKline(row: unknown[]): Kline {
  const open = parseFloat(row[1] as string)
  const close = parseFloat(row[4] as string)
  return { time: row[0] as number, open, close, mid: (open + close) / 2 }
}

// Market mid price (USDC per ETH) at the block's minute. Returns null on failure.
export async function minutePrice(minuteMs: number): Promise<number | null> {
  const key = Math.floor(minuteMs / 60_000) * 60_000
  if (minuteCache.has(key)) return minuteCache.get(key)!
  try {
    const url = `${config.binance}?symbol=ETHUSDC&interval=1m&startTime=${key}&limit=1`
    const res = await fetch(url)
    if (!res.ok) throw new Error('http ' + res.status)
    const j = await res.json()
    const val = Array.isArray(j) && j.length ? parseKline(j[0]).mid : null
    minuteCache.set(key, val)
    return val
  } catch {
    minuteCache.set(key, null)
    return null
  }
}

// A real market-price series for the leash chart. Returns [] on failure.
export async function priceSeries(startMs: number, endMs: number): Promise<Kline[]> {
  const key = Math.floor(startMs / 60_000) + ':' + Math.floor(endMs / 60_000)
  if (seriesCache.has(key)) return seriesCache.get(key)!
  try {
    const url = `${config.binance}?symbol=ETHUSDC&interval=1m&startTime=${Math.floor(startMs)}&endTime=${Math.floor(endMs)}&limit=1000`
    const res = await fetch(url)
    if (!res.ok) throw new Error('http ' + res.status)
    const j = await res.json()
    const rows = Array.isArray(j) ? j.map(parseKline) : []
    seriesCache.set(key, rows)
    return rows
  } catch {
    return []
  }
}
