// One refresh round of the live page against mainnet RPCs; prints the rows.
// Run: npx tsx scripts/check-live.ts
import { liveRound } from '../src/lib/liveQuote.ts'

const r = await liveRound()
console.log(`head ${r.head} target ${r.target} makers ${r.makerNames.join(', ') || '-'} ${r.titanError ?? ''}`)
console.log(`base fee ${(Number(r.baseFee) / 1e9).toFixed(4)} gwei, gas price ${(Number(r.gasPrice) / 1e9).toFixed(4)} gwei, ETH ${r.ethUsd}`)
for (const w of r.rows) {
  const f = (x: bigint | null) => (x === null ? '-' : w.dir === 'usdc' ? (Number(x) / 1e18).toFixed(6) + ' WETH' : (Number(x) / 1e6).toFixed(4) + ' USDC')
  console.log(
    `${w.dir}-in $${w.usd}`.padEnd(18),
    'best', (w.best?.name ?? '-').padEnd(20), f(w.best?.out ?? null).padEnd(18),
    'makers', f(w.makers).padEnd(18),
    'bps', w.bps === null ? '-' : w.bps.toFixed(2),
    'usd', w.diffUsd === null ? '-' : w.diffUsd.toFixed(2),
    'gas$', w.extraGasUsd.toFixed(3),
    'after', w.afterUsd === null ? '-' : w.afterUsd.toFixed(2), w.afterBps === null ? '-' : w.afterBps.toFixed(2) + 'bps',
    'gate', w.gate, w.makersErr ?? '',
  )
  if (w.alts.some((a) => a.out === null)) console.log('   alt failures:', w.alts.filter((a) => a.out === null).map((a) => a.name + ': ' + a.err).join('; '))
}
