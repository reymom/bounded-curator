import { decodeAbiParameters, encodeFunctionData, parseAbi, type Hex } from 'viem'
import { config, swapConfig, type Address } from '../config'
import { rpcRaw } from './rpc'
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

// The makers' state comes from Titan's public endpoint, not from the RPC list.
async function titanCall(method: string): Promise<{ result?: unknown; error?: string }> {
  try {
    const res = await fetch(swapConfig.titan, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params: [] }), signal: AbortSignal.timeout(8_000) })
    const j = await res.json()
    return j.error ? { error: String(j.error.message ?? 'error') } : { result: j.result }
  } catch (e) {
    return { error: (e as Error).message }
  }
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

export async function fetchMakerState(): Promise<MakerState> {
  const r = await titanCall('titan_getPammVenues')
  if (r.error || !r.result) throw new Error('Titan endpoint: ' + (r.error ?? 'no result'))
  const venues = (r.result as { venues: Array<{ slot: number; blockNumber: number; maker: string; stateOverride: Overrides }> }).venues
  if (!venues.length) throw new Error('Titan endpoint returned no venues')
  // Every venue's latest entry is what the builder would place, also for a maker that has not published in the newest
  // slot, so all entries are merged, older slots first so that a newer entry wins. The scorecard's fixtures do the same.
  const slot = Math.max(...venues.map((v) => v.slot))
  const newest = venues.filter((v) => v.slot === slot)
  const ordered = [...venues].sort((x, y) => x.slot - y.slot)
  return {
    overrides: mergeOverrides(ordered),
    slot,
    target: BigInt(Math.max(...newest.map((v) => v.blockNumber))),
    makers: [...new Set(venues.map((v) => v.maker))].sort(),
  }
}

export type QuoteResult = { out: bigint | null; error?: string; gasPrice?: bigint }

// The hook's gate reads tx.gasprice, and an eth_call without a gas price runs at zero, where the gate opens for any size.
// So the v4 quotes are simulated at the gas price the swap would pay, from an account given the balance that needs.
const SIM_FROM = '0x1111111111111111111111111111111111111111'
const SIM_BALANCE = '0x' + (10n ** 20n).toString(16)
export const simGasPrice = (baseFee: bigint): bigint => (baseFee * 9n) / 8n + 100_000_000n // next block's ceiling plus a 0.1 gwei tip

async function ethCall(to: string, data: Hex, tag: string, makers?: MakerState, gasPrice?: bigint): Promise<QuoteResult> {
  const call: Record<string, string> = { to, data, gas: '0x' + (30_000_000).toString(16) }
  const state: Overrides = { ...(makers?.overrides ?? {}) }
  if (gasPrice !== undefined) {
    call.from = SIM_FROM
    call.gasPrice = '0x' + gasPrice.toString(16)
    state[SIM_FROM] = { balance: SIM_BALANCE }
  }
  const params: unknown[] = [call, tag]
  if (makers || gasPrice !== undefined) params.push(state)
  if (makers) params.push({ number: '0x' + makers.target.toString(16), time: '0x' + (swapConfig.genesis + swapConfig.slotSeconds * makers.slot).toString(16) })
  const r = await rpcRaw('eth_call', params)
  if (r.error || typeof r.result !== 'string' || r.result.length < 66) {
    // An endpoint that refuses the gas price or the balance override still gets a quote, at gas price zero.
    if (gasPrice !== undefined) return ethCall(to, data, tag, makers)
    const msg = r.error?.message ?? 'empty result'
    return { out: null, error: msg }
  }
  const [out] = decodeAbiParameters([{ type: 'uint256' }], ('0x' + r.result.slice(2, 66)) as Hex)
  return { out, gasPrice }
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

export async function quoteAll(opts: { hook: Address; zeroForOne: boolean; amountIn: bigint }): Promise<Quotes> {
  const { hook, zeroForOne, amountIn } = opts
  const [tin, tout] = zeroForOne ? [config.currency0.address, config.currency1.address] : [config.currency1.address, config.currency0.address]

  let state: MakerState | null = null
  let makersError: string | undefined
  try { state = await fetchMakerState() } catch (e) { makersError = (e as Error).message }

  const headRes = await rpcRaw('eth_blockNumber', [])
  const head = BigInt(String(headRes.result ?? '0x0'))
  // The makers' state is for the block being built; simulate on its parent (or on the head when that is not yet known).
  const tag = state && head >= state.target - 1n ? '0x' + (state.target - 1n).toString(16) : 'latest'

  const blk = await rpcRaw('eth_getBlockByNumber', [tag, false])
  const bf = (blk.result as { baseFeePerGas?: string } | null)?.baseFeePerGas
  const gasPrice = bf ? simGasPrice(BigInt(bf)) : undefined

  const v3Data = (fee: number) => encodeFunctionData({ abi: v3QuoterAbi, functionName: 'quoteExactInputSingle', args: [{ tokenIn: tin, tokenOut: tout, amountIn, fee, sqrtPriceLimitX96: 0n }] })
  const v4Data = encodeFunctionData({ abi: v4QuoterAbi, functionName: 'quoteExactInputSingle', args: [{ poolKey: poolKeyFor(hook), zeroForOne, exactAmount: amountIn, hookData: '0x' }] })

  const [v3, v3Low, plain, fresh] = await Promise.all([
    ethCall(swapConfig.v3Quoter, v3Data(swapConfig.v3Fees[0]), tag),
    ethCall(swapConfig.v3Quoter, v3Data(swapConfig.v3Fees[1]), tag),
    ethCall(swapConfig.v4Quoter, v4Data, tag, undefined, gasPrice),
    state ? ethCall(swapConfig.v4Quoter, v4Data, tag, state, gasPrice) : Promise.resolve<QuoteResult>({ out: null, error: makersError }),
  ])
  return { head, target: state?.target ?? null, makers: state?.makers ?? [], v3, v3Low, plain, fresh, makersError, state }
}

export const bpsOver = (a: bigint, b: bigint): number => (b === 0n ? 0 : Number(((a - b) * 10_000_000n) / b) / 1000)
