// Writes public/data/curves.json: what a swap gets at twelve sizes from $100 to $100,000, in both directions, in bps against
// Uniswap v3 0.05% at the same size. The hook and each maker are quoted under Titan's state for the block it is building;
// Uniswap's pools are quoted on the parent block without it. Before gas.
// Run: npx tsx scripts/build-curves.ts
import { writeFileSync } from 'node:fs'
import { resolve, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { curvesRound } from '../src/lib/curves.ts'

const c = await curvesRound()
writeFileSync(resolve(dirname(fileURLToPath(import.meta.url)), '../public/data/curves.json'), JSON.stringify(c, null, 1) + '\n')
console.log('quoted on block', c.block, 'for target', c.target, 'ETH', c.ethUsd, new Date(c.at).toISOString())
for (const dir of ['usdc', 'weth'] as const) {
  console.log(dir, 'in')
  for (const [name, v] of Object.entries(c.dirs[dir].lines)) console.log(' ', name.padEnd(20), v.map((x) => (x === null ? ' null' : x.toFixed(1).padStart(6))).join(' '))
}
