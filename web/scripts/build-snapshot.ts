// Writes public/data/live_snapshot.json: one live round (quotes at $1k, $10k and $50k, makers against Uniswap's best pool).
// The site shows it, labelled, when the live reads fail.
// Run: npx tsx scripts/build-snapshot.ts
import { writeFileSync } from 'node:fs'
import { resolve, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { liveRound } from '../src/lib/liveQuote.ts'
import { toSnapshot } from '../src/lib/snapshot.ts'

const out = resolve(dirname(fileURLToPath(import.meta.url)), '../public/data/live_snapshot.json')
const snap = toSnapshot(await liveRound())
writeFileSync(out, JSON.stringify(snap, null, 1) + '\n')
console.log('block', snap.block, 'target', snap.target, 'makers', snap.makers.join(', '))
for (const r of snap.rows) console.log(r.dir, r.usd, r.alt, r.uniswap, r.makers, r.bps, r.afterBps)
