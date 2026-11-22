import { encodeFunctionData, decodeFunctionResult, decodeErrorResult, hexToString, parseAbi } from 'viem'
import { client, rawCall, withRetry } from './rpc'
import { config } from '../config'
import refAbi from '../abi/reference.json'

const venuesAbi = parseAbi(['function venues() view returns (address[])'])

export interface BlockInfo {
  number: bigint
  timestamp: bigint
  builder: string
  builderRaw: string
  txCount: number
  isTitan: boolean
}

const BUILDER_PATTERNS: Array<[RegExp, string]> = [
  [/titan/i, 'Titan'],
  [/buildernet|builder-net/i, 'BuilderNet'],
  [/beaverbuild/i, 'beaverbuild'],
  [/rsync/i, 'rsync'],
  [/quasar/i, 'Quasar'],
]

export function decodeBuilder(extraData: `0x${string}`): { name: string; raw: string } {
  let raw = ''
  try {
    raw = hexToString(extraData).replace(/[^\x20-\x7e]/g, '').trim()
  } catch {
    raw = ''
  }
  for (const [re, name] of BUILDER_PATTERNS) if (re.test(raw)) return { name, raw }
  return { name: raw || 'unknown', raw }
}

export async function fetchRecentBlocks(count = 10): Promise<BlockInfo[]> {
  return withRetry(async () => {
    const latest = await client.getBlockNumber()
    const nums: bigint[] = []
    for (let i = 0n; i < BigInt(count); i++) nums.push(latest - i)
    const blocks = await Promise.all(nums.map((n) => client.getBlock({ blockNumber: n })))
    return blocks
      .map((b) => {
        const { name, raw } = decodeBuilder(b.extraData)
        return {
          number: b.number,
          timestamp: b.timestamp,
          builder: name,
          builderRaw: raw,
          txCount: b.transactions.length,
          isTitan: name === 'Titan',
        }
      })
      .sort((a, b) => Number(a.number - b.number))
  })
}

export interface ReferenceReading {
  ok: boolean
  mid?: number // USDC per ETH
  bestBid?: number
  bestAsk?: number
  venuesUsed?: number
  errorName?: string
  errorArgs?: Record<string, string>
  raw?: string
}

const SCALE = 1e6 // mid is quote-raw per base-raw × 1e18 → human USDC/ETH = mid / 1e6

// Read the market makers' reference at a block tag. tryRead first (no revert),
// then read() to surface the decoded revert reason when there is no fresh quote.
export async function readReferenceAt(block: bigint | 'latest'): Promise<ReferenceReading> {
  const tryData = encodeFunctionData({ abi: refAbi, functionName: 'tryRead' })
  const tr = await rawCall(config.priceReference, tryData, block)
  if (tr.ok) {
    try {
      const dec = decodeFunctionResult({ abi: refAbi, functionName: 'tryRead', data: tr.data }) as unknown as [boolean, { mid: bigint; bestBid: bigint; bestAsk: bigint; venuesUsed: bigint }]
      const ok = dec[0]
      const r = dec[1]
      if (ok) {
        return { ok: true, mid: Number(r.mid) / SCALE, bestBid: Number(r.bestBid) / SCALE, bestAsk: Number(r.bestAsk) / SCALE, venuesUsed: Number(r.venuesUsed) }
      }
    } catch {
      /* fall through to read() */
    }
  }
  const readData = encodeFunctionData({ abi: refAbi, functionName: 'read' })
  const rd = await rawCall(config.priceReference, readData, block)
  if (rd.ok) {
    try {
      const r = decodeFunctionResult({ abi: refAbi, functionName: 'read', data: rd.data }) as unknown as { mid: bigint; bestBid: bigint; bestAsk: bigint; venuesUsed: bigint }
      return { ok: true, mid: Number(r.mid) / SCALE, bestBid: Number(r.bestBid) / SCALE, bestAsk: Number(r.bestAsk) / SCALE, venuesUsed: Number(r.venuesUsed) }
    } catch {
      return { ok: false, errorName: 'Unreadable', raw: rd.data }
    }
  }
  if (rd.data) {
    try {
      const d = decodeErrorResult({ abi: refAbi, data: rd.data })
      const item = (refAbi as Array<{ type: string; name?: string; inputs?: Array<{ name: string }> }>).find((e) => e.type === 'error' && e.name === d.errorName)
      const names = item?.inputs?.map((i) => i.name) ?? []
      const args: Record<string, string> = {}
      const a = d.args as unknown
      if (Array.isArray(a)) a.forEach((v, i) => { args[names[i] || String(i)] = String(v) })
      else if (a && typeof a === 'object') for (const k of Object.keys(a)) args[k] = String((a as Record<string, unknown>)[k])
      return { ok: false, errorName: d.errorName, errorArgs: args }
    } catch {
      return { ok: false, errorName: 'Reverted', raw: rd.data }
    }
  }
  return { ok: false, errorName: 'NoReference', raw: rd.message }
}

export async function readVenues(): Promise<string[]> {
  try {
    const v = await client.readContract({ address: config.priceReference, abi: venuesAbi, functionName: 'venues' })
    return [...v]
  } catch {
    return []
  }
}
