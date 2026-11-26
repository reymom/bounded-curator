import { decodeAbiParameters, encodeFunctionData, parseAbi, type Hex } from 'viem'
import { config, swapConfig, VAULT_2_1_HOOK, type Address } from '../config'
import { fetchMakerState, type MakerState } from './swapQuote'
import { poolKeyFor } from './swapEncode'

// The makers against Uniswap's best pool, for six inputs, in one round of JSON-RPC batch requests.
export const SIZES_USD = [1000, 10000, 50000] as const
export const EXTRA_GAS = 1_500_000n // maker attempt over a direct v3 swap (mainnet: ~1.6-1.8M against ~0.15M)
export const PRIORITY_WEI = 50_000_000n // 0.05 gwei
export const GATE_EDGE_BPS = 4n
export const GATE_PREMIUM_GAS = 1_300_000n
const ZERO: Address = '0x0000000000000000000000000000000000000000'

const v4QuoterAbi = parseAbi([
  'struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }',
  'struct QuoteExactSingleParams { PoolKey poolKey; bool zeroForOne; uint128 exactAmount; bytes hookData; }',
  'function quoteExactInputSingle(QuoteExactSingleParams params) returns (uint256 amountOut, uint256 gasEstimate)',
])
const v3QuoterAbi = parseAbi([
  'struct QuoteExactInputSingleParams { address tokenIn; address tokenOut; uint256 amountIn; uint24 fee; uint160 sqrtPriceLimitX96; }',
  'function quoteExactInputSingle(QuoteExactInputSingleParams params) returns (uint256 amountOut, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate)',
])

type Call = { method: string; params: unknown[] }
type Res = { result?: unknown; error?: { message?: string } }

async function post(url: string, body: unknown): Promise<{ status: number; json: unknown }> {
  const res = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) })
  let json: unknown = null
  try { json = await res.json() } catch { /* not json */ }
  return { status: res.status, json }
}

// One JSON-RPC batch. Retries a rate limit once after a pause; if the node refuses the batch as a whole
// it is sent again in chunks. Throws only when nothing usable came back.
export async function rpcBatch(url: string, calls: Call[]): Promise<Res[]> {
  const send = async (chunk: Call[]): Promise<Res[]> => {
    const body = chunk.map((c, i) => ({ jsonrpc: '2.0', id: i, method: c.method, params: c.params }))
    let lastErr = 'network error'
    for (let attempt = 0; attempt < 2; attempt++) {
      try {
        const { status, json } = await post(url, body)
        if (Array.isArray(json)) {
          const out: Res[] = chunk.map(() => ({ error: { message: 'missing response' } }))
          for (const r of json as Array<Res & { id: number }>) if (typeof r.id === 'number' && r.id < out.length) out[r.id] = r
          return out
        }
        lastErr = status === 429 || status >= 500 ? 'http ' + status : ((json as Res | null)?.error?.message ?? 'batch refused (http ' + status + ')')
        if (status === 429) { await new Promise((r) => setTimeout(r, 1500)); continue }
        break
      } catch (e) { lastErr = (e as Error).message; await new Promise((r) => setTimeout(r, 800)) }
    }
    throw new Error(lastErr)
  }
  try { return await send(calls) } catch (e) {
    if (/http 429/.test((e as Error).message)) throw e
    const out: Res[] = []
    for (let i = 0; i < calls.length; i += 6) out.push(...(await send(calls.slice(i, i + 6))))
    return out
  }
}

const dec = (r: Res): bigint | null => {
  if (r.error || typeof r.result !== 'string' || r.result.length < 66) return null
  const [v] = decodeAbiParameters([{ type: 'uint256' }], ('0x' + r.result.slice(2, 66)) as Hex)
  return v
}
const errOf = (r: Res): string | undefined => (dec(r) === null ? (r.error?.message ?? 'empty result').replace(/^execution reverted:?\s*/i, '').slice(0, 120) : undefined)

export type Leg = { name: string; out: bigint | null; err?: string }
export type LiveRow = {
  dir: 'usdc' | 'weth'
  usd: number
  amountIn: bigint
  alts: Leg[]
  best: Leg | null // the Uniswap pool with the largest output
  makers: bigint | null // the vault pool under Titan's overrides
  makersErr?: string
  bps: number | null // makers against best, before gas
  diffUsd: number | null
  extraGasUsd: number
  afterUsd: number | null
  afterBps: number | null
  gate: boolean
}
export type LiveRound = {
  at: number
  head: bigint
  target: bigint | null
  makerNames: string[]
  titanError?: string
  baseFee: bigint
  gasPrice: bigint
  ethUsd: number
  rows: LiveRow[]
}

const isoBps = (a: bigint, b: bigint): number => (b === 0n ? 0 : Number(((a - b) * 10_000_000n) / b) / 1000)

export async function liveRound(rpcUrl = config.rpc, hook: Address = VAULT_2_1_HOOK): Promise<LiveRound> {
  const usdc = config.currency0.address, weth = config.currency1.address
  let state: MakerState | null = null
  let titanError: string | undefined
  const titan = fetchMakerState().then((s) => { state = s }, (e) => { titanError = (e as Error).message })

  const v3Call = (tin: Address, tout: Address, amountIn: bigint, fee: number, tag: string): Call => ({
    method: 'eth_call',
    params: [{ to: swapConfig.v3Quoter, gas: '0x1c9c380', data: encodeFunctionData({ abi: v3QuoterAbi, functionName: 'quoteExactInputSingle', args: [{ tokenIn: tin, tokenOut: tout, amountIn, fee, sqrtPriceLimitX96: 0n }] }) }, tag],
  })
  const v4Call = (key: ReturnType<typeof poolKeyFor>, zeroForOne: boolean, amountIn: bigint, tag: string, st?: MakerState): Call => {
    const params: unknown[] = [{ to: swapConfig.v4Quoter, gas: '0x1c9c380', data: encodeFunctionData({ abi: v4QuoterAbi, functionName: 'quoteExactInputSingle', args: [{ poolKey: key, zeroForOne, exactAmount: amountIn, hookData: '0x' }] }) }, tag]
    if (st) params.push(st.overrides, { number: '0x' + st.target.toString(16), time: '0x' + (swapConfig.genesis + swapConfig.slotSeconds * st.slot).toString(16) })
    return { method: 'eth_call', params }
  }

  // Batch 1: head, latest base fee, the v3 0.05% spot for one WETH.
  const [bn, blk, spot] = await rpcBatch(rpcUrl, [
    { method: 'eth_blockNumber', params: [] },
    { method: 'eth_getBlockByNumber', params: ['latest', false] },
    v3Call(weth, usdc, 10n ** 18n, 500, 'latest'),
  ])
  await titan
  const head = BigInt(String(bn.result ?? '0x0'))
  const baseHex = (blk.result as { baseFeePerGas?: string } | null)?.baseFeePerGas
  const spotOut = dec(spot)
  if (head === 0n || !baseHex || spotOut === null) throw new Error('RPC: ' + (bn.error?.message ?? blk.error?.message ?? spot.error?.message ?? 'incomplete answer'))
  const baseFee = BigInt(baseHex)
  const ethUsd = Number(spotOut) / 1e6
  const gasPrice = baseFee + PRIORITY_WEI
  const st = state as MakerState | null
  // The makers' state is for the block being built; simulate on its parent.
  const tag = st && head >= st.target - 1n ? '0x' + (st.target - 1n).toString(16) : 'latest'
  const useOv = st !== null && tag !== 'latest'

  const nativeKey = { currency0: ZERO, currency1: usdc, fee: swapConfig.poolFee, tickSpacing: swapConfig.tickSpacing, hooks: ZERO }
  const vaultKey = poolKeyFor(hook)

  type Plan = { dir: 'usdc' | 'weth'; usd: number; amountIn: bigint; at: number }
  const plans: Plan[] = []
  const calls: Call[] = []
  for (const dir of ['usdc', 'weth'] as const) {
    for (const usd of SIZES_USD) {
      const amountIn = dir === 'usdc' ? BigInt(usd) * 10n ** 6n : BigInt(Math.round((usd / ethUsd) * 1e6)) * 10n ** 12n
      const [tin, tout] = dir === 'usdc' ? [usdc, weth] : [weth, usdc]
      plans.push({ dir, usd, amountIn, at: calls.length })
      calls.push(
        v3Call(tin, tout, amountIn, 500, tag),
        v3Call(tin, tout, amountIn, 100, tag),
        v4Call(nativeKey, dir === 'weth', amountIn, tag), // native ETH is currency0: selling WETH is zeroForOne
        v4Call(vaultKey, dir === 'usdc', amountIn, tag, useOv ? (st as MakerState) : undefined),
      )
    }
  }
  const res = await rpcBatch(rpcUrl, calls)

  const rows: LiveRow[] = plans.map((p) => {
    const [r500, r100, rNat, rVault] = res.slice(p.at, p.at + 4)
    const alts: Leg[] = [
      { name: 'Uniswap v3 0.05%', out: dec(r500), err: errOf(r500) },
      { name: 'Uniswap v3 0.01%', out: dec(r100), err: errOf(r100) },
      { name: 'Uniswap v4 ETH/USDC', out: dec(rNat), err: errOf(rNat) },
    ]
    const ok = alts.filter((a) => a.out !== null)
    const best = ok.length ? ok.reduce((m, a) => ((a.out as bigint) > (m.out as bigint) ? a : m)) : null
    const makers = useOv ? dec(rVault) : null
    const makersErr = !st ? (titanError ?? 'Titan returned no state for the coming block') : !useOv ? 'the coming block is not yet the next one on this RPC' : errOf(rVault)
    const toUsd = (raw: bigint) => (p.dir === 'usdc' ? (Number(raw) / 1e18) * ethUsd : Number(raw) / 1e6)
    const extraGasUsd = (Number(EXTRA_GAS * gasPrice) / 1e18) * ethUsd
    const diffUsd = best && makers !== null ? toUsd(makers) - toUsd(best.out as bigint) : null
    const afterUsd = diffUsd === null ? null : diffUsd - extraGasUsd
    const notional = p.dir === 'weth' ? p.amountIn : (alts[0].out ?? 0n)
    return {
      dir: p.dir, usd: p.usd, amountIn: p.amountIn, alts, best, makers, makersErr: makers === null ? makersErr : undefined,
      bps: best && makers !== null ? isoBps(makers, best.out as bigint) : null,
      diffUsd, extraGasUsd, afterUsd,
      afterBps: afterUsd !== null && best ? (afterUsd / toUsd(best.out as bigint)) * 1e4 : null,
      gate: (notional * GATE_EDGE_BPS) / 10_000n >= GATE_PREMIUM_GAS * gasPrice,
    }
  })
  return { at: Date.now(), head, target: st?.target ?? null, makerNames: st?.makers ?? [], titanError, baseFee, gasPrice, ethUsd, rows }
}
