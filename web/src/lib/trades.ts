import { client } from './rpc'
import { config, ROUTERS } from '../config'
import { minutePrice } from './binance'
import { shortAddr } from './format'
import type { SwapLog } from './events'

export interface TradeRow {
  block: bigint
  timestamp: bigint
  txHash: string
  route: string
  isOwn: boolean
  side: 'buy' | 'sell' // buy = bought WETH, sell = sold WETH
  weth: number
  usdc: number
  price: number
  market: number | null
  offBps: number | null
  lpUsd: number | null
  notional: number
  fees: number
  givenUp: number | null
}

const blockCache = new Map<string, bigint>()
async function blockTimestamp(n: bigint): Promise<bigint> {
  const k = n.toString()
  if (blockCache.has(k)) return blockCache.get(k)!
  const b = await client.getBlock({ blockNumber: n })
  blockCache.set(k, b.timestamp)
  return b.timestamp
}

async function routeLabel(txHash: `0x${string}`): Promise<string> {
  const [tx, rc] = await Promise.all([
    client.getTransaction({ hash: txHash }),
    client.getTransactionReceipt({ hash: txHash }),
  ])
  const to = tx.to?.toLowerCase() ?? ''
  if (ROUTERS[to]) return ROUTERS[to]
  if (to && to === tx.from.toLowerCase()) return 'a smart account'
  for (const log of rc.logs) {
    const a = log.address.toLowerCase()
    if (ROUTERS[a]) return ROUTERS[a]
  }
  return 'contract ' + shortAddr(to)
}

const FEE = config.poolFee / 1e6

export async function enrichTrades(swaps: SwapLog[]): Promise<TradeRow[]> {
  // Group Swap logs by transaction: a router may split one trade into several.
  const groups = new Map<string, SwapLog[]>()
  for (const s of swaps) {
    const arr = groups.get(s.transactionHash) ?? []
    arr.push(s)
    groups.set(s.transactionHash, arr)
  }
  const rows = await Promise.all(
    [...groups.entries()].map(async ([txHash, logs]): Promise<TradeRow> => {
      const first = logs[0]
      const amt = (l: SwapLog) => l.args as { amount0: bigint; amount1: bigint; sender: string }
      const a0 = logs.reduce((s, l) => s + amt(l).amount0, 0n)
      const a1 = logs.reduce((s, l) => s + amt(l).amount1, 0n)
      const isOwn = amt(first).sender.toLowerCase() === config.helper.toLowerCase()
      const timestamp = await blockTimestamp(first.blockNumber)
      const usdc = Math.abs(Number(a0)) / 1e6
      const weth = Math.abs(Number(a1)) / 1e18
      const price = weth > 0 ? usdc / weth : 0
      const side: 'buy' | 'sell' = a1 > 0n ? 'buy' : 'sell'
      const notional = usdc
      const fees = notional * FEE

      let route = 'the vault’s own rebalance'
      let market: number | null = null
      if (!isOwn) {
        route = await routeLabel(txHash as `0x${string}`)
        const minuteMs = Math.floor(Number(timestamp) / 60) * 60_000
        market = await minutePrice(minuteMs)
      }
      const offBps = market != null && market > 0 ? (price / market - 1) * 1e4 : null
      const lpUsd = market != null ? -Number(a0) / 1e6 + (-Number(a1) / 1e18) * market : null
      const givenUp = lpUsd != null ? fees - lpUsd : null
      return { block: first.blockNumber, timestamp, txHash, route, isOwn, side, weth, usdc, price, market, offBps, lpUsd, notional, fees, givenUp }
    }),
  )
  return rows.sort((a, b) => Number(a.block - b.block))
}

export interface TradeTotals {
  fees: number
  givenUp: number | null
  lp: number | null
  count: number
}

export function tradeTotals(rows: TradeRow[]): TradeTotals {
  const ext = rows.filter((r) => !r.isOwn)
  const fees = ext.reduce((s, r) => s + r.fees, 0)
  const haveMarket = ext.every((r) => r.lpUsd != null) && ext.length > 0
  const lp = haveMarket ? ext.reduce((s, r) => s + (r.lpUsd ?? 0), 0) : null
  const givenUp = lp != null ? fees - lp : null
  return { fees, givenUp, lp, count: ext.length }
}
