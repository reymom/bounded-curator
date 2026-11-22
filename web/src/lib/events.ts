import { parseAbi, type AbiEvent, type Log } from 'viem'
import { client, withRetry } from './rpc'
import { config } from '../config'

export const hookEventsAbi = parseAbi([
  'event Rebalanced(bytes32 indexed intentHash, uint256 refMid, int24 rangeCentre, uint256 venuesUsed)',
  'event RebalanceDetail(bytes32 indexed intentHash, int24 tickLower, int24 tickUpper, uint256 rangeDeviationBps, uint256 poolDeviationBps, uint160 poolSqrtPriceX96, uint128 liquidity)',
  'event Refused(bytes32 indexed intentHash, uint8 reason, uint256 refMid)',
  'event Deposited(address indexed sender, address indexed recipient, uint256 shares, uint256 amount0, uint256 amount1)',
  'event Withdrawn(address indexed sender, address indexed recipient, uint256 shares, uint256 amount0, uint256 amount1)',
])
export const swapEventAbi = parseAbi([
  'event Swap(bytes32 indexed id, address indexed sender, int128 amount0, int128 amount1, uint160 sqrtPriceX96, uint128 liquidity, int24 tick, uint24 fee)',
])

// A mined log with non-null block fields and loosely-typed args (cast at use).
export interface ELog {
  blockNumber: bigint
  transactionHash: `0x${string}`
  logIndex: number
  eventName: string
  args: Record<string, unknown>
}
export type SwapLog = ELog

export interface ChainEvents {
  rebalanced: ELog[]
  detail: ELog[]
  refused: ELog[]
  deposited: ELog[]
  withdrawn: ELog[]
  swaps: SwapLog[]
  fromBlock: bigint
  toBlock: bigint
}

type MinedLog = Log<bigint, number, false, AbiEvent, true>

function toELog(l: MinedLog, name: string): ELog {
  return {
    blockNumber: l.blockNumber,
    transactionHash: l.transactionHash,
    logIndex: l.logIndex,
    eventName: name,
    args: (l.args ?? {}) as Record<string, unknown>,
  }
}

async function logsChunked(address: `0x${string}`, event: AbiEvent, from: bigint, to: bigint, name: string, args?: Record<string, unknown>): Promise<ELog[]> {
  const out: ELog[] = []
  for (let start = from; start <= to; start += config.logChunk) {
    const end = start + config.logChunk - 1n > to ? to : start + config.logChunk - 1n
    const part = await withRetry(() =>
      client.getLogs({ address, event, args: args as never, fromBlock: start, toBlock: end }),
    )
    for (const l of part as MinedLog[]) out.push(toELog(l, name))
  }
  return out
}

const byBlock = (a: ELog, b: ELog) => Number(a.blockNumber - b.blockNumber) || a.logIndex - b.logIndex

export async function fetchEvents(from: bigint, to: bigint): Promise<ChainEvents> {
  const [reb, det, ref, dep, wit, swp] = await Promise.all([
    logsChunked(config.hook, hookEventsAbi[0], from, to, 'Rebalanced'),
    logsChunked(config.hook, hookEventsAbi[1], from, to, 'RebalanceDetail'),
    logsChunked(config.hook, hookEventsAbi[2], from, to, 'Refused'),
    logsChunked(config.hook, hookEventsAbi[3], from, to, 'Deposited'),
    logsChunked(config.hook, hookEventsAbi[4], from, to, 'Withdrawn'),
    logsChunked(config.poolManager, swapEventAbi[0], from, to, 'Swap', { id: config.poolId }),
  ])
  return {
    rebalanced: reb.sort(byBlock),
    detail: det.sort(byBlock),
    refused: ref.sort(byBlock),
    deposited: dep.sort(byBlock),
    withdrawn: wit.sort(byBlock),
    swaps: swp.sort(byBlock),
    fromBlock: from,
    toBlock: to,
  }
}

// Merge an incremental fetch into the cached set, de-duplicating by tx hash + log index.
export function mergeEvents(base: ChainEvents, inc: ChainEvents): ChainEvents {
  const key = (l: ELog) => l.transactionHash + ':' + l.logIndex
  const merge = (a: ELog[], b: ELog[]) => {
    const seen = new Set(a.map(key))
    const add = b.filter((l) => !seen.has(key(l)))
    return [...a, ...add].sort(byBlock)
  }
  return {
    rebalanced: merge(base.rebalanced, inc.rebalanced),
    detail: merge(base.detail, inc.detail),
    refused: merge(base.refused, inc.refused),
    deposited: merge(base.deposited, inc.deposited),
    withdrawn: merge(base.withdrawn, inc.withdrawn),
    swaps: merge(base.swaps, inc.swaps),
    fromBlock: base.fromBlock,
    toBlock: inc.toBlock,
  }
}

export function latestDetail(events: ChainEvents): { tickLower: number; tickUpper: number; liquidity: bigint } | undefined {
  const d = events.detail[events.detail.length - 1]
  if (!d) return undefined
  const a = d.args as { tickLower: number; tickUpper: number; liquidity: bigint }
  return { tickLower: Number(a.tickLower), tickUpper: Number(a.tickUpper), liquidity: a.liquidity }
}
