import { decodeAbiParameters, encodeFunctionData, parseAbi, type Hex } from 'viem'
import { config, swapConfig, type Address } from '../config'
import { rpcRaw } from './rpc'
import { fetchMakerState, type MakerState } from './swapQuote'
import { poolKeyFor } from './swapEncode'

// What a swap gets at each size, in bps against Uniswap v3 0.05% at the same size.
export const CURVE_SIZES_USD = [100, 200, 500, 1000, 2000, 5000, 10000, 20000, 30000, 50000, 70000, 100000] as const
// The five makers the hook sells dust to. Their own quote(), called under Titan's state, is the maker's price for that size alone.
export const MAKER_ADDRESSES: Record<string, Address> = {
  Goliath: '0x4367985a63063fc970b009c6e599e9225181f551',
  Bebop: '0xb09aaa8933626d7e4c48d65dad2d77021cfbca9a',
  'El Zorro': '0xcf211b4dd0d2be5c173ea57bcf938fc61d1d3bd3',
  Kipseli: '0x71e790dd841c8a9061487cb3e78c288e75ce0b3d',
  Tempest: '0x00000003f1ec2379e79f58e12ec6c4f51ee92149',
}

export type CurveDir = {
  v3: Array<number | null> // Uniswap v3 0.05% output, in tokens: the zero line
  lines: Record<string, Array<number | null>> // bps against v3 at the same size, null where there was no quote
}
export type Curves = {
  block: number // the block the quotes were taken on (the parent of the block Titan is building)
  target: number // the block Titan is building
  at: number // ms since epoch
  ethUsd: number
  sizes: number[]
  dirs: { usdc: CurveDir; weth: CurveDir }
}

export const LINE_HOOK = 'Hook'
export const LINE_V3_LOW = 'Uniswap v3 0.01%'
export const LINE_V4 = 'Uniswap v4 hookless'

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
const makerAbi = parseAbi(['function quote(address tokenIn, address tokenOut, uint256 amountIn) returns (uint256 amountOut)'])

type Call = { method: string; params: unknown[] }
const dec = (r: { result?: unknown; error?: unknown }): bigint | null => {
  if (r.error || typeof r.result !== 'string' || r.result.length < 66) return null
  return decodeAbiParameters([{ type: 'uint256' }], ('0x' + r.result.slice(2, 66)) as Hex)[0]
}
// A zero output is a venue that does not quote the size, not a price.
const bpsOf = (a: bigint | null, b: bigint | null): number | null => (a === null || b === null || a === 0n || b === 0n ? null : Number(((a - b) * 10_000_000n) / b) / 1000)

export async function curvesRound(hook: Address = config.hook): Promise<Curves> {
  const usdc = config.currency0.address, weth = config.currency1.address
  const st: MakerState = await fetchMakerState()
  const bn = await rpcRaw('eth_blockNumber', [])
  const head = BigInt(String(bn.result ?? '0x0'))
  if (head === 0n) throw new Error('RPC: no head')
  if (head < st.target - 1n) throw new Error('the coming block is not yet the next one on this RPC')
  const parent = st.target - 1n
  const tag = '0x' + parent.toString(16)
  const time = '0x' + (swapConfig.genesis + swapConfig.slotSeconds * st.slot).toString(16)
  const withOv = (params: unknown[]): unknown[] => [...params, st.overrides, { number: '0x' + st.target.toString(16), time }]

  const v3Call = (tin: Address, tout: Address, amountIn: bigint, fee: number): Call => ({
    method: 'eth_call',
    params: [{ to: swapConfig.v3Quoter, gas: '0x1c9c380', data: encodeFunctionData({ abi: v3QuoterAbi, functionName: 'quoteExactInputSingle', args: [{ tokenIn: tin, tokenOut: tout, amountIn, fee, sqrtPriceLimitX96: 0n }] }) }, tag],
  })
  const v4Call = (key: ReturnType<typeof poolKeyFor>, zeroForOne: boolean, amountIn: bigint, ov: boolean): Call => {
    const p: unknown[] = [{ to: swapConfig.v4Quoter, gas: '0x1c9c380', data: encodeFunctionData({ abi: v4QuoterAbi, functionName: 'quoteExactInputSingle', args: [{ poolKey: key, zeroForOne, exactAmount: amountIn, hookData: '0x' }] }) }, tag]
    return { method: 'eth_call', params: ov ? withOv(p) : p }
  }
  const makerCall = (addr: Address, tin: Address, tout: Address, amountIn: bigint): Call => ({
    method: 'eth_call',
    params: withOv([{ to: addr, gas: '0x1c9c380', data: encodeFunctionData({ abi: makerAbi, functionName: 'quote', args: [tin, tout, amountIn] }) }, tag]),
  })

  const spot = dec(await rpcRaw(...(Object.values(v3Call(weth, usdc, 10n ** 18n, 500)) as [string, unknown[]])))
  if (spot === null) throw new Error('RPC: no spot quote')
  const ethUsd = Number(spot) / 1e6

  const nativeKey = { currency0: ZERO, currency1: usdc, fee: swapConfig.poolFee, tickSpacing: swapConfig.tickSpacing, hooks: ZERO }
  const vaultKey = poolKeyFor(hook)
  const names = Object.keys(MAKER_ADDRESSES)
  const per = 4 + names.length // v3 0.05%, v3 0.01%, v4 hookless, hook, then the makers
  const calls: Call[] = []
  for (const dir of ['usdc', 'weth'] as const) {
    for (const usd of CURVE_SIZES_USD) {
      const amountIn = dir === 'usdc' ? BigInt(usd) * 10n ** 6n : BigInt(Math.round((usd / ethUsd) * 1e6)) * 10n ** 12n
      const [tin, tout] = dir === 'usdc' ? [usdc, weth] : [weth, usdc]
      calls.push(
        v3Call(tin, tout, amountIn, 500),
        v3Call(tin, tout, amountIn, 100),
        v4Call(nativeKey, dir === 'weth', amountIn, false), // native ETH is currency0: selling WETH is zeroForOne
        v4Call(vaultKey, dir === 'usdc', amountIn, true),
        ...names.map((n) => makerCall(MAKER_ADDRESSES[n], tin, tout, amountIn)),
      )
    }
  }
  const res = await Promise.all(calls.map((c) => rpcRaw(c.method, c.params)))
  if (res.every((r) => dec(r) === null)) throw new Error('RPC: no quotes')

  const dirs = {} as Curves['dirs']
  let at = 0
  for (const dir of ['usdc', 'weth'] as const) {
    const scale = dir === 'usdc' ? 1e18 : 1e6
    const d: CurveDir = { v3: [], lines: { [LINE_V3_LOW]: [], [LINE_V4]: [], [LINE_HOOK]: [] } }
    for (const n of names) d.lines[n] = []
    for (let i = 0; i < CURVE_SIZES_USD.length; i++, at += per) {
      const q = res.slice(at, at + per).map(dec)
      d.v3.push(q[0] === null ? null : Number(q[0]) / scale)
      d.lines[LINE_V3_LOW].push(bpsOf(q[1], q[0]))
      d.lines[LINE_V4].push(bpsOf(q[2], q[0]))
      d.lines[LINE_HOOK].push(bpsOf(q[3], q[0]))
      names.forEach((n, k) => d.lines[n].push(bpsOf(q[4 + k], q[0])))
    }
    dirs[dir] = d
  }
  return { block: Number(parent), target: Number(st.target), at: Date.now(), ethUsd, sizes: [...CURVE_SIZES_USD], dirs }
}

let cached: Promise<Curves | null> | null = null
// The committed snapshot, written by scripts/build-curves.ts.
export function loadCurves(): Promise<Curves | null> {
  cached ??= fetch('./data/curves.json').then((r) => (r.ok ? (r.json() as Promise<Curves>) : null)).catch(() => null)
  return cached
}
