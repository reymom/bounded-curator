import { decodeAbiParameters, encodeFunctionData, parseAbi, type Hex } from 'viem'
import { config, swapConfig, type Address } from '../config'
import { poolKeyFor } from './swapEncode'

type Json = Record<string, unknown>
export type Overrides = Record<string, Json>

export type MakerState = { overrides: Overrides; slot: number; target: bigint; makers: string[] }

const v4QuoterAbi = parseAbi([
  'struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }',
  'struct QuoteExactSingleParams { PoolKey poolKey; bool zeroForOne; uint128 exactAmount; bytes hookData; }',
  'function quoteExactInputSingle(QuoteExactSingleParams params) returns (uint256 amountOut, uint256 gasEstimate)',
])
const v3QuoterAbi = parseAbi([
  'struct QuoteExactInputSingleParams { address tokenIn; address tokenOut; uint256 amountIn; uint24 fee; uint160 sqrtPriceLimitX96; }',
  'function quoteExactInputSingle(QuoteExactInputSingleParams params) returns (uint256 amountOut, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate)',
])

export async function rpcRaw(url: string, method: string, params: unknown[]): Promise<{ result?: unknown; error?: { message?: string; data?: unknown } }> {
  let last = 'network error'
  for (let i = 0; i < 3; i++) {
    try {
      const res = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }) })
      if (res.status === 429 || res.status >= 500) { last = 'http ' + res.status; await new Promise((r) => setTimeout(r, 600 * (i + 1))); continue }
      return await res.json()
    } catch (e) {
      last = (e as Error).message
      await new Promise((r) => setTimeout(r, 600 * (i + 1)))
    }
  }
  return { error: { message: last } }
}

// Deep merge as the reference quote script does: `state` / `stateDiff` maps merge key by key, other fields are replaced.
export function mergeOverrides(venues: Array<{ stateOverride: Overrides }>): Overrides {
  const merged: Overrides = {}
  for (const v of venues) {
    for (const [account, ov] of Object.entries(v.stateOverride)) {
      const t = (merged[account.toLowerCase()] ??= {})
      for (const [k, val] of Object.entries(ov)) {
        if ((k === 'state' || k === 'stateDiff') && val && typeof val === 'object') {
          t[k] = { ...((t[k] as Json) ?? {}), ...(val as Json) }
        } else t[k] = val
      }
    }
  }
  return merged
}

export async function fetchMakerState(rpcUrl = config.rpc): Promise<MakerState> {
  void rpcUrl
  const r = await rpcRaw(swapConfig.titan, 'titan_getPammVenues', [])
  if (r.error || !r.result) throw new Error('Titan endpoint: ' + (r.error?.message ?? 'no result'))
  const venues = (r.result as { venues: Array<{ slot: number; blockNumber: number; maker: string; stateOverride: Overrides }> }).venues
  if (!venues.length) throw new Error('Titan endpoint returned no venues')
  const slot = Math.max(...venues.map((v) => v.slot))
  const newest = venues.filter((v) => v.slot === slot)
  return {
    overrides: mergeOverrides(newest),
    slot,
    target: BigInt(Math.max(...newest.map((v) => v.blockNumber))),
    makers: [...new Set(newest.map((v) => v.maker))].sort(),
  }
}

export type QuoteResult = { out: bigint | null; error?: string }

async function ethCall(rpcUrl: string, to: string, data: Hex, tag: string, makers?: MakerState): Promise<QuoteResult> {
  const params: unknown[] = [{ to, data, gas: '0x' + (30_000_000).toString(16) }, tag]
  if (makers) params.push(makers.overrides, { number: '0x' + makers.target.toString(16), time: '0x' + (swapConfig.genesis + swapConfig.slotSeconds * makers.slot).toString(16) })
  const r = await rpcRaw(rpcUrl, 'eth_call', params)
  if (r.error || typeof r.result !== 'string' || r.result.length < 66) {
    const msg = r.error?.message ?? 'empty result'
    return { out: null, error: msg }
  }
  const [out] = decodeAbiParameters([{ type: 'uint256' }], ('0x' + r.result.slice(2, 66)) as Hex)
  return { out }
}

export type Quotes = {
  head: bigint
  target: bigint | null
  makers: string[]
  v3: QuoteResult // 0.05%
  v3Low: QuoteResult // 0.01%
  plain: QuoteResult
  fresh: QuoteResult
  makersError?: string
  state: MakerState | null
}

export async function quoteAll(opts: { hook: Address; zeroForOne: boolean; amountIn: bigint; rpcUrl?: string }): Promise<Quotes> {
  const rpcUrl = opts.rpcUrl ?? config.rpc
  const { hook, zeroForOne, amountIn } = opts
  const [tin, tout] = zeroForOne ? [config.currency0.address, config.currency1.address] : [config.currency1.address, config.currency0.address]

  let state: MakerState | null = null
  let makersError: string | undefined
  try { state = await fetchMakerState() } catch (e) { makersError = (e as Error).message }

  const headRes = await rpcRaw(rpcUrl, 'eth_blockNumber', [])
  const head = BigInt(String(headRes.result ?? '0x0'))
  // The makers' state is for the block being built; simulate on its parent (or on the head when that is not yet known).
  const tag = state && head >= state.target - 1n ? '0x' + (state.target - 1n).toString(16) : 'latest'

  const v3Data = (fee: number) => encodeFunctionData({ abi: v3QuoterAbi, functionName: 'quoteExactInputSingle', args: [{ tokenIn: tin, tokenOut: tout, amountIn, fee, sqrtPriceLimitX96: 0n }] })
  const v4Data = encodeFunctionData({ abi: v4QuoterAbi, functionName: 'quoteExactInputSingle', args: [{ poolKey: poolKeyFor(hook), zeroForOne, exactAmount: amountIn, hookData: '0x' }] })

  const [v3, v3Low, plain, fresh] = await Promise.all([
    ethCall(rpcUrl, swapConfig.v3Quoter, v3Data(swapConfig.v3Fees[0]), tag),
    ethCall(rpcUrl, swapConfig.v3Quoter, v3Data(swapConfig.v3Fees[1]), tag),
    ethCall(rpcUrl, swapConfig.v4Quoter, v4Data, tag),
    state ? ethCall(rpcUrl, swapConfig.v4Quoter, v4Data, tag, state) : Promise.resolve<QuoteResult>({ out: null, error: makersError }),
  ])
  return { head, target: state?.target ?? null, makers: state?.makers ?? [], v3, v3Low, plain, fresh, makersError, state }
}

export const bpsOver = (a: bigint, b: bigint): number => (b === 0n ? 0 : Number(((a - b) * 10_000_000n) / b) / 1000)
