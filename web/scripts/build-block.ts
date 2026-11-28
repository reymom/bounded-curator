// Writes public/data/block_<N>.json: the transaction list of a mainnet block built by Titan, the receipt of the swap in it,
// and the parent-block quotes of Uniswap's pools for the same input. The home page animation replays this file and reads
// nothing from the chain at runtime.
// Run: npx tsx scripts/build-block.ts [--block N] [--swap 0xhash] [--hook 0xaddr] [--dir weth|usdc] [--builder Titan]
// Defaults: the final hook's swap, block 26,502,249, WETH in and USDC out.
import { writeFileSync } from 'node:fs'
import { resolve, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { decodeAbiParameters, encodeFunctionData, parseAbi, type Hex } from 'viem'
import { config, swapConfig } from '../src/config.ts'

const arg = (name: string, def: string): string => {
  const i = process.argv.indexOf('--' + name)
  return i >= 0 && process.argv[i + 1] ? process.argv[i + 1] : def
}
const BLOCK = Number(arg('block', '26502249'))
const SWAP = arg('swap', '0xac633a64552aec02fc3983e7d23ac15861d6f1d339a88a21b8fa7f16c89085eb').toLowerCase()
const DIR = arg('dir', 'weth') as 'weth' | 'usdc' // the token the swap sells
const BUILDER = arg('builder', 'Titan')
const REGISTRY = '0xda7afeed021eafc1c1af9c362de477dad0396b81' // where the makers' price updates are sent in this block
const HOOK = arg('hook', config.hook).toLowerCase()
const MAKERS: Record<string, string> = {
  '0x4367985a63063fc970b009c6e599e9225181f551': 'Goliath',
  '0xb09aaa8933626d7e4c48d65dad2d77021cfbca9a': 'Bebop',
  '0xcf211b4dd0d2be5c173ea57bcf938fc61d1d3bd3': 'El Zorro',
  '0x71e790dd841c8a9061487cb3e78c288e75ce0b3d': 'Kipseli',
  '0x00000003f1ec2379e79f58e12ec6c4f51ee92149': 'Tempest',
}
// The address an update names in its calldata, mapped to the maker whose Titan state (titan_getPammVenues) holds it.
// 0xb09999a4 is in Bebop's state, 0xc9a956b5 in Kipseli's; the other two are the makers' own addresses.
const UPDATE_TARGETS: Record<string, string> = {
  '0xb09999a44e3240193193be9dd99cc73c8cc945a6': 'Bebop',
  '0xcf211b4dd0d2be5c173ea57bcf938fc61d1d3bd3': 'El Zorro',
  '0xc9a956b5196dfe110debe8781857bc8b97d32091': 'Kipseli',
  '0x00000003f1ec2379e79f58e12ec6c4f51ee92149': 'Tempest',
}
const TRANSFER = '0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef'
const ZERO = '0x0000000000000000000000000000000000000000'
const RPCS = ['https://ethereum-rpc.publicnode.com', 'https://eth.drpc.org', 'https://rpc.mevblocker.io']

type Rpc = { result?: any; error?: { message?: string } }
async function rpc(method: string, params: unknown[]): Promise<any> {
  for (const u of RPCS) {
    try {
      const res = await fetch(u, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }) })
      const j = (await res.json()) as Rpc
      if (j.result !== undefined && j.result !== null) return j.result
    } catch { /* next */ }
  }
  throw new Error('no RPC answered ' + method)
}
const hex = (n: number) => '0x' + n.toString(16)
const addr = (topic: string) => ('0x' + topic.slice(26)).toLowerCase()

const block = await rpc('eth_getBlockByNumber', [hex(BLOCK), true])
const receipt = await rpc('eth_getTransactionReceipt', [SWAP])
if (Number(BigInt(receipt.blockNumber)) !== BLOCK) throw new Error('the swap is not in block ' + BLOCK)
const swapIndex = Number(BigInt(receipt.transactionIndex))

const txs = (block.transactions as any[]).map((t) => {
  const index = Number(BigInt(t.transactionIndex))
  const to: string | null = t.to ? String(t.to).toLowerCase() : null
  const input = String(t.input)
  let maker: string | undefined
  if (to === REGISTRY) {
    for (let o = 10; o + 64 <= input.length && !maker; o += 64) maker = UPDATE_TARGETS['0x' + input.slice(o + 24, o + 64).toLowerCase()]
  }
  // Only the updates of the makers the hook prices, placed before the swap, count as updates; any other transaction is ordinary here.
  const kind = t.hash.toLowerCase() === SWAP ? 'swap' : maker && index < swapIndex ? 'update' : 'other'
  return { index, hash: t.hash as string, from: String(t.from).toLowerCase(), to, selector: input.slice(0, 10), kind, ...(maker ? { maker } : {}) }
})
const updates = txs.filter((t) => t.kind === 'update').map((t) => t.index)
const registryCalls = (block.transactions as any[]).filter((t) => t.to && String(t.to).toLowerCase() === REGISTRY).map((t) => Number(BigInt(t.transactionIndex)))

const usdc = config.currency0.address.toLowerCase()
const weth = config.currency1.address.toLowerCase()
const [tin, tout] = DIR === 'weth' ? [weth, usdc] : [usdc, weth]
const dec = (a: string) => (a === usdc ? 6 : 18)
const logs = receipt.logs as any[]
const isT = (l: any, token: string) => l.address.toLowerCase() === token && l.topics[0] === TRANSFER
const callerContract = String(txs[swapIndex].to)

// What the swap sold: the input the caller settles to the pool manager. What it received: the first output transfer to the caller.
const settle = logs.find((l) => isT(l, tin) && addr(l.topics[1]) === callerContract)
const amountInRaw = BigInt(settle.data)
const received = logs.find((l) => isT(l, tout) && addr(l.topics[2]) === callerContract)
const amountOutRaw = BigInt(received.data)
const amountIn = Number(amountInRaw) / 10 ** dec(tin)
const amountOut = Number(amountOutRaw) / 10 ** dec(tout)

// Dust sales: the small input transfers to a maker, and the output the hook receives for each, read from the receipt.
// The fill: the large input transfer to one maker (from the hook or from the pool manager).
const dust: Array<{ maker: string; address: string; amountIn: number; amountOut: number }> = []
let fill: { maker: string; address: string; amountIn: number } | null = null
for (const l of logs.filter((x) => isT(x, tin) && MAKERS[addr(x.topics[2])])) {
  const m = addr(l.topics[2])
  const raw = BigInt(l.data)
  if (raw * 100n < amountInRaw) {
    const after = logs.slice(logs.indexOf(l) + 1).find((x) => isT(x, tout) && addr(x.topics[2]) === HOOK)
    dust.push({ maker: MAKERS[m], address: m, amountIn: Number(raw) / 10 ** dec(tin), amountOut: after ? Number(BigInt(after.data)) / 10 ** dec(tout) : 0 })
  } else fill = { maker: MAKERS[m], address: m, amountIn: Number(raw) / 10 ** dec(tin) }
}
if (!fill) throw new Error('no fill transfer to a maker')

// Uniswap at the parent block, for the same input.
const parent = hex(BLOCK - 1)
const v3Abi = parseAbi(['struct P { address tokenIn; address tokenOut; uint256 amountIn; uint24 fee; uint160 sqrtPriceLimitX96; }', 'function quoteExactInputSingle(P p) returns (uint256, uint160, uint32, uint256)'])
const v4Abi = parseAbi([
  'struct K { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }',
  'struct Q { K poolKey; bool zeroForOne; uint128 exactAmount; bytes hookData; }',
  'function quoteExactInputSingle(Q p) returns (uint256, uint256)',
])
const call = async (to: string, data: Hex) => {
  const r = (await rpc('eth_call', [{ to, data, gas: '0x1c9c380' }, parent])) as Hex
  return decodeAbiParameters([{ type: 'uint256' }], ('0x' + r.slice(2, 66)) as Hex)[0]
}
const v3 = (fee: number) => call(swapConfig.v3Quoter, encodeFunctionData({ abi: v3Abi, functionName: 'quoteExactInputSingle', args: [{ tokenIn: tin as Hex, tokenOut: tout as Hex, amountIn: amountInRaw, fee, sqrtPriceLimitX96: 0n }] }))
// Native ETH is currency0 of the hookless v4 pool, so selling WETH is zeroForOne.
const v4 = () => call(swapConfig.v4Quoter, encodeFunctionData({ abi: v4Abi, functionName: 'quoteExactInputSingle', args: [{ poolKey: { currency0: ZERO, currency1: usdc as Hex, fee: swapConfig.poolFee, tickSpacing: swapConfig.tickSpacing, hooks: ZERO }, zeroForOne: DIR === 'weth', exactAmount: amountInRaw, hookData: '0x' }] }))
const [q500, q100, q4] = await Promise.all([v3(500), v3(100), v4()])
const d = 10 ** dec(tout)
const pools = [
  { name: 'Uniswap v3 0.05%', out: Number(q500) / d },
  { name: 'Uniswap v3 0.01%', out: Number(q100) / d },
  { name: 'Uniswap v4 hookless', out: Number(q4) / d },
]
const best = pools.reduce((m, p) => (p.out > m.out ? p : m))
const bps = ((Number(amountOutRaw) - best.out * d) / (best.out * d)) * 1e4

const out = {
  source: 'Ethereum mainnet, read with scripts/build-block.ts',
  block: {
    number: BLOCK, hash: block.hash, timestamp: Number(BigInt(block.timestamp)), builder: BUILDER,
    txCount: txs.length, gasUsed: Number(BigInt(block.gasUsed)), baseFeeGwei: Number(BigInt(block.baseFeePerGas)) / 1e9,
  },
  swap: {
    hash: SWAP, index: swapIndex, hook: HOOK, caller: callerContract.toLowerCase(),
    tokenIn: DIR === 'weth' ? 'WETH' : 'USDC', tokenOut: DIR === 'weth' ? 'USDC' : 'WETH',
    amountIn, amountOut, gasUsed: Number(BigInt(receipt.gasUsed)), status: receipt.status,
    dust, fill, updates,
  },
  uniswap: { parentBlock: BLOCK - 1, pools, best: best.name, out: best.out },
  bps,
  txs,
}
writeFileSync(resolve(dirname(fileURLToPath(import.meta.url)), `../public/data/block_${BLOCK}.json`), JSON.stringify(out) + '\n')
console.log('registry calls at', registryCalls.join(','), '; maker updates:', txs.filter((t) => t.kind === 'update').map((t) => t.index + ':' + t.maker).join(' '))
console.log('txs', txs.length, 'swap at', swapIndex, 'updates at', updates.join(','), 'builder-field', block.miner)
console.log('amountIn', amountIn, tin === weth ? 'WETH' : 'USDC', 'out', amountOut)
console.log('dust', dust.map((x) => x.maker + ' ' + x.amountIn + '->' + x.amountOut).join('; '))
console.log('fill', fill)
console.log('best', best.name, best.out, 'bps', bps.toFixed(3))
console.log(pools.map((p) => p.name + ' ' + p.out).join('; '))
