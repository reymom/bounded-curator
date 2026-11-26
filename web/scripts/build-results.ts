// Turns the scorecard rows into public/data/scorecard.json, with the method of
// bc-aggregator/script/scorecard_report.py (same definitions, same percentile rule).
// Run: node scripts/build-results.ts [path/to/rows.jsonl]   (Node 22.6+ with type stripping, or npx tsx)
import { readFileSync, writeFileSync } from 'node:fs'
import { resolve, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const rowsPath = process.argv[2] ?? resolve(here, '../../../bc-aggregator/test/fixtures/scorecard/rows.jsonl')
const outPath = resolve(here, '../public/data/scorecard.json')

type Leg = { ok: boolean; out: number; gas: number }
type Row = {
  forkBlock: number; targetBlock: number; baseFee: number; ethUsdE6: number; dir: 'usdc_in' | 'weth_in'; usd: number
  amountIn: number; hook: Leg; v3_500: Leg; v3_100: Leg; v4_native: Leg; filled: boolean; fresh: boolean; v3Quote: number
}
// Raw text of the big integers, for the gate (exact integer arithmetic, as in the report).
const text = readFileSync(rowsPath, 'utf8').split('\n').filter((l) => l.trim())
const rows: Row[] = text.map((l) => JSON.parse(l))
const big: Array<{ amountIn: bigint; v3Quote: bigint }> = text.map((l) => ({
  amountIn: BigInt(/"amountIn":(\d+)/.exec(l)![1]),
  v3Quote: BigInt(/"v3Quote":(\d+)/.exec(l)![1]),
}))

const ALTS = ['v3_500', 'v3_100', 'v4_native'] as const
const EDGE_BPS = 4n, PREMIUM_GAS = 1_300_000n
const GWEI = 1e9
const SCEN: Array<[string, number | null]> = [['base', null], ['1gwei', GWEI], ['5gwei', 5 * GWEI]]

function pct(xs: number[], q: number): number {
  const s = [...xs].sort((a, b) => a - b)
  if (s.length === 1) return s[0]
  const k = (s.length - 1) * q
  const lo = Math.floor(k)
  const hi = Math.min(lo + 1, s.length - 1)
  return s[lo] + (s[hi] - s[lo]) * (k - lo)
}
const valueUsd = (r: Row, out: number) => (r.dir === 'usdc_in' ? (out / 1e18) * (r.ethUsdE6 / 1e6) : out / 1e6)
const gasUsd = (r: Row, gas: number, gp: number) => ((gas * gp) / 1e18) * (r.ethUsdE6 / 1e6)

function evaluate(r: Row, b: { amountIn: bigint; v3Quote: bigint }, gpWei: number | null) {
  const gp = gpWei === null ? r.baseFee : gpWei
  const alts = ALTS.filter((n) => r[n].ok).map((n) => [n, r[n]] as const)
  const bestBefore = Math.max(...alts.map(([, a]) => valueUsd(r, a.out)))
  const hookGross = r.hook.ok ? valueUsd(r, r.hook.out) : 0
  const before = ((hookGross - bestBefore) / bestBefore) * 1e4
  const altNet = alts.map(([n, a]) => [n, valueUsd(r, a.out) - gasUsd(r, a.gas, gp)] as const)
  const best = altNet.reduce((m, x) => (x[1] > m[1] ? x : m))
  const hookNet = r.hook.ok ? hookGross - gasUsd(r, r.hook.gas, gp) : -gasUsd(r, r.hook.gas, gp)
  const after = ((hookNet - best[1]) / bestBefore) * 1e4
  const notional = r.dir === 'weth_in' ? b.amountIn : b.v3Quote
  const gate = (notional * EDGE_BPS) / 10_000n >= PREMIUM_GAS * BigInt(Math.round(gp))
  return { before, after, bestName: best[0], gate, hookNet, altNet: best[1] }
}

const stat = (xs: number[]) => ({
  median: pct(xs, 0.5), p10: pct(xs, 0.1), p90: pct(xs, 0.9),
  win: xs.filter((x) => x > 0).length / xs.length, worst: Math.min(...xs),
})

const sizes = [...new Set(rows.map((r) => r.usd))].sort((a, b) => a - b)
const blocks = [...new Set(rows.map((r) => r.targetBlock))].sort((a, b) => a - b)
const groups: unknown[] = []
for (const dir of ['usdc_in', 'weth_in'] as const) {
  for (const usd of sizes) {
    const idx = rows.map((_, i) => i).filter((i) => rows[i].dir === dir && rows[i].usd === usd).sort((a, b) => rows[a].targetBlock - rows[b].targetBlock)
    if (!idx.length) continue
    const sel = idx.map((i) => rows[i])
    const scen: Record<string, unknown> = {}
    for (const [name, gp] of SCEN) scen[name] = stat(idx.map((i) => evaluate(rows[i], big[i], gp).after))
    const baseEv = idx.map((i) => evaluate(rows[i], big[i], null))
    groups.push({
      dir, usd, states: sel.length,
      fresh: sel.filter((r) => r.fresh).length,
      hookGasMedian: pct(sel.map((r) => r.hook.gas), 0.5),
      before: stat(idx.map((i) => evaluate(rows[i], big[i], null).before)),
      after: scen,
      gateYesBase: baseEv.filter((e) => e.gate).length,
      // after-gas bps at the base fee, one per state, ordered by target block
      perState: baseEv.map((e, k) => [sel[k].targetBlock, Math.round(e.after * 100) / 100, sel[k].fresh ? 1 : 0]),
    })
  }
}
const bestCounts: Record<string, number> = {}
rows.forEach((r, i) => { const n = evaluate(r, big[i], null).bestName; bestCounts[n] = (bestCounts[n] ?? 0) + 1 })
const fees = rows.map((r) => r.baseFee / GWEI), prices = rows.map((r) => r.ethUsdE6 / 1e6)
const out = {
  source: 'fork',
  states: blocks.length, rows: rows.length, firstBlock: blocks[0], lastBlock: blocks[blocks.length - 1],
  reverted: rows.filter((r) => !r.hook.ok).length,
  ethUsd: [Math.min(...prices), Math.max(...prices)], baseFeeGwei: [Math.min(...fees), Math.max(...fees)],
  bestAlternativeShare: Object.fromEntries(Object.entries(bestCounts).map(([k, v]) => [k, v / rows.length])),
  groups,
}
writeFileSync(outPath, JSON.stringify(out) + '\n')
console.log('wrote', outPath, rows.length, 'rows', blocks.length, 'states')
for (const g of groups as Array<{ dir: string; usd: number; after: Record<string, { median: number; win: number }>; before: { median: number } }>)
  console.log(g.dir, g.usd, 'before', g.before.median.toFixed(2), 'base', g.after.base.median.toFixed(2), (g.after.base.win * 100).toFixed(0) + '%', '1g', g.after['1gwei'].median.toFixed(2), '5g', g.after['5gwei'].median.toFixed(2))
console.log('best alt share', out.bestAlternativeShare)
