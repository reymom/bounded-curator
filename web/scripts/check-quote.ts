// Quotes one WETH->USDC swap the way the page does, from the makers and Uniswap v3 on the chain RPC.
// Run: npx tsx scripts/check-quote.ts 0.6 [0xhook]
import { quoteAll, bpsOver } from '../src/lib/swapQuote.ts'
import { config } from '../src/config.ts'

const weth = Number(process.argv[2] ?? '0.6')
const hook = (process.argv[3] ?? config.hook) as `0x${string}`
const q = await quoteAll({ hook, zeroForOne: false, amountIn: BigInt(Math.round(weth * 1e18)) })
const f = (x: bigint | null) => (x === null ? '-' : (Number(x) / 1e6).toFixed(8))
console.log(`target ${q.target} head ${q.head} makers ${q.makers.join(', ')}`)
console.log('v3 0.05%  ', f(q.v3.out), q.v3.error ?? '')
console.log('v3 0.01%  ', f(q.v3Low.out), q.v3Low.error ?? '')
console.log('plain     ', f(q.plain.out), q.plain.error ?? '')
console.log('titan     ', f(q.fresh.out), q.fresh.error ?? '')
console.log('simulated gas price (gwei)', q.plain.gasPrice === undefined ? 'none, fell back to zero' : Number(q.plain.gasPrice) / 1e9, q.fresh.gasPrice === undefined ? 'none' : Number(q.fresh.gasPrice) / 1e9)
if (q.v3.out && q.fresh.out) console.log('vs v3', bpsOver(q.fresh.out, q.v3.out).toFixed(1), 'bps')
