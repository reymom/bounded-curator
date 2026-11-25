// Checks that the page's swap encoding equals what Foundry's `cast abi-encode` produces
// (the same calls as bc-aggregator/script/public_swaps.py encode()).
// Run: npx tsx scripts/check-encode.ts
import { execFileSync } from 'node:child_process'
import { encodeV4SwapInput, poolKeyFor } from '../src/lib/swapEncode.ts'
import { config } from '../src/config.ts'

const cast = (...a: string[]) => execFileSync('cast', a, { encoding: 'utf8' }).trim()
const hook = '0xE5cdD7431Cf1395AE287c2BE1876b76d14322888' as const
const key = poolKeyFor(hook)
const keyStr = `(${config.currency0.address},${config.currency1.address},500,10,${hook})`

function viaCast(zfo: boolean, amountIn: bigint, minOut: bigint): string {
  const tin = zfo ? config.currency0.address : config.currency1.address
  const tout = zfo ? config.currency1.address : config.currency0.address
  const p0 = cast('abi-encode', 'f(((address,address,uint24,int24,address),bool,uint128,uint128,bytes))', `(${keyStr},${zfo},${amountIn},${minOut},0x)`)
  const p1 = cast('abi-encode', 'f(address,uint256)', tin, String(amountIn))
  const p2 = cast('abi-encode', 'f(address,uint256)', tout, String(minOut))
  return cast('abi-encode', 'f(bytes,bytes[])', '0x060c0f', `[${p0},${p1},${p2}]`)
}

let bad = 0
for (const [zfo, a, m] of [[true, 1_200_000n, 700_000_000_000_000n], [false, 600_000_000_000_000n, 1_000_000n]] as const) {
  const mine = encodeV4SwapInput(key, zfo, a, m)
  const ref = viaCast(zfo, a, m)
  const ok = mine.toLowerCase() === ref.toLowerCase()
  if (!ok) bad++
  console.log(ok ? 'match' : 'MISMATCH', zfo ? 'USDC->WETH' : 'WETH->USDC', mine.length, 'chars')
}
process.exit(bad ? 1 : 0)
