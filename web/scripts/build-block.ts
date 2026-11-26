// Writes public/data/block_26495331.json: the transaction list of mainnet block 26,495,331 (built by Titan), the receipt
// of the $10,000 swap in it, and the parent-block quotes of Uniswap's pools for the same input.
// The home page animation replays this file and reads nothing from the chain at runtime.
// Run: npx tsx scripts/build-block.ts
import { writeFileSync } from 'node:fs'
import { resolve, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { decodeAbiParameters, encodeFunctionData, parseAbi, type Hex } from 'viem'
import { config, swapConfig } from '../src/config.ts'

const BLOCK = 26495331
const SWAP = '0x74c10cc39f6749915e0d79e451b960e97c977dec57b76935d409952d3af6bd42'
const REGISTRY = '0xda7afeed021eafc1c1af9c362de477dad0396b81' // where the makers' price updates are sent in this block
const HOOK = '0x1ad15c862bc534f0c82be4d3f18fac6cf85f6888'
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
const swapIndex = Number(BigInt(receipt.transactionIndex))

const txs = (block.transactions as any[]).map((t) => {
  const index = Number(BigInt(t.transactionIndex))
  const to: string | null = t.to ? String(t.to).toLowerCase() : null
  const kind = t.hash.toLowerCase() === SWAP ? 'swap' : to === REGISTRY ? 'update' : 'other'
  const input = String(t.input)
  let maker: string | undefined
  if (kind === 'update') {
    for (let o = 10; o + 64 <= input.length && !maker; o += 64) maker = UPDATE_TARGETS['0x' + input.slice(o + 24, o + 64).toLowerCase()]
  }
  return { index, hash: t.hash as string, from: String(t.from).toLowerCase(), to, selector: input.slice(0, 10), kind, ...(maker ? { maker } : {}) }
})
const updates = txs.filter((t) => t.kind === 'update').map((t) => t.index)

// Dust sales: USDC the hook sends to a maker (0.1 USDC each), then the fill's USDC, which goes to one maker, and the WETH that comes back from the maker's pool, read from the receipt.
const logs = receipt.logs as any[]
const usdc = config.currency0.address.toLowerCase()
const weth = config.currency1.address.toLowerCase()
const dust: Array<{ maker: string; address: string; usdcIn: number; wethOut: number }> = []
let fill: { maker: string; address: string; usdcIn: number } | null = null
const toMaker = logs.filter((l) => l.address.toLowerCase() === usdc && l.topics[0] === TRANSFER && MAKERS[addr(l.topics[2])])
for (const l of toMaker) {
  const m = addr(l.topics[2])
  const amt = Number(BigInt(l.data)) / 1e6
  if (amt < 1000) {
    // WETH the hook received for it: the next WETH transfer into the hook after this log.
    const after = logs.slice(logs.indexOf(l) + 1).find((x) => x.address.toLowerCase() === weth && x.topics[0] === TRANSFER && addr(x.topics[2]) === HOOK)
    dust.push({ maker: MAKERS[m], address: m, usdcIn: amt, wethOut: after ? Number(BigInt(after.data)) / 1e18 : 0 })
  } else fill = { maker: MAKERS[m], address: m, usdcIn: amt }
}
// What the user received: the WETH transfer to the swap's sender-side contract at the end of the unlock.
const callerContract = String(txs[swapIndex].to)
const wethToCaller = logs.filter((l) => l.address.toLowerCase() === weth && l.topics[0] === TRANSFER && addr(l.topics[2]) === callerContract)[0]
const wethOutRaw = BigInt(wethToCaller.data)

// Uniswap at the parent block, for the same 10,000 USDC.
const amountIn = 10_000n * 10n ** 6n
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
const v3 = (fee: number) => call(swapConfig.v3Quoter, encodeFunctionData({ abi: v3Abi, functionName: 'quoteExactInputSingle', args: [{ tokenIn: usdc as Hex, tokenOut: weth as Hex, amountIn, fee, sqrtPriceLimitX96: 0n }] }))
const v4 = () => call(swapConfig.v4Quoter, encodeFunctionData({ abi: v4Abi, functionName: 'quoteExactInputSingle', args: [{ poolKey: { currency0: ZERO, currency1: usdc as Hex, fee: 500, tickSpacing: 10, hooks: ZERO }, zeroForOne: false, exactAmount: amountIn, hookData: '0x' }] }))
const [q500, q100, q4] = await Promise.all([v3(500), v3(100), v4()])
const pools = [
  { name: 'Uniswap v3 0.05%', out: Number(q500) / 1e18 },
  { name: 'Uniswap v3 0.01%', out: Number(q100) / 1e18 },
  { name: 'Uniswap v4 hookless', out: Number(q4) / 1e18 },
]
const best = pools.reduce((m, p) => (p.out > m.out ? p : m))
const hookOut = Number(wethOutRaw) / 1e18

const out = {
  source: 'Ethereum mainnet, read with scripts/build-block.ts',
  block: {
    number: BLOCK, hash: block.hash, timestamp: Number(BigInt(block.timestamp)), builder: 'Titan',
    txCount: txs.length, gasUsed: Number(BigInt(block.gasUsed)), baseFeeGwei: Number(BigInt(block.baseFeePerGas)) / 1e9,
  },
  swap: {
    hash: SWAP, index: swapIndex, usdcIn: 10_000, wethOut: hookOut, gasUsed: Number(BigInt(receipt.gasUsed)), status: receipt.status,
    dust, fill, updates,
  },
  uniswap: { parentBlock: BLOCK - 1, pools, best: best.name, wethOut: best.out },
  bps: ((hookOut - best.out) / best.out) * 1e4,
  txs,
}
writeFileSync(resolve(dirname(fileURLToPath(import.meta.url)), '../public/data/block_26495331.json'), JSON.stringify(out) + '\n')
console.log(txs.filter((t) => t.kind === 'update').map((t) => t.index + ':' + t.maker).join(' '))
console.log('txs', txs.length, 'swap at', swapIndex, 'updates at', updates.join(','))
console.log('dust', dust.map((d) => d.maker + ' ' + d.usdcIn + '->' + d.wethOut).join('; '))
console.log('fill', fill)
console.log('hook out', hookOut, 'best', best.name, best.out, 'bps', out.bps.toFixed(3))
console.log(pools.map((p) => p.name + ' ' + p.out).join('; '))
