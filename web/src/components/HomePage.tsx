import { config } from '../config'
import { BlockAnimation } from './BlockAnimation'
import { LiveStrip } from './LiveStrip'
import { Reveal, SectionHead } from './ui'

const STEPS: Array<[string, string]> = [
  ['Quote', 'In beforeSwap the hook quotes the whole input on Uniswap v3 and, where the pair has one, on a hookless v4 pool. The better quote is the baseline: v3 0.05% for this USDC/WETH pool.'],
  ['Dust sale', 'The hook sells a small amount to each maker. Titan, Quasar and BuilderNet place the makers’ price updates directly in front of a trade with those makers.'],
  ['Fill', 'If the makers pay more than the baseline, the swap fills through them, less 1 bp. Otherwise the attempt is undone and the whole input goes to Uniswap’s price.'],
]

export function HomePage() {
  return (
    <div>
      <section className="pt-6 sm:pt-8 pb-5">
        <h1 className="font-extrabold tracking-tight text-[32px] sm:text-[46px] leading-[1.05] max-w-4xl">Uniswap swaps at the makers’ price</h1>
        <p className="mut mt-3 max-w-3xl text-[16px] sm:text-[18px] leading-relaxed">A Uniswap v4 hook that fills swaps through Ethereum’s propAMM makers when they pay more than Uniswap, and through Uniswap when they do not.</p>
        <div className="flex flex-wrap gap-3 mt-4">
          <a className="btn btn-hot" href="#/swap">Quote a swap</a>
          <a className="btn" href="#/results">Results</a>
          <a className="btn" target="_blank" rel="noopener" href={config.etherscan + '/address/' + config.hook}>Hook on Etherscan</a>
          <a className="btn" target="_blank" rel="noopener" href={config.github}>GitHub</a>
        </div>
      </section>

      <section className="mt-4">
        <BlockAnimation />
        <p className="note mt-2 !text-[11px]">Mainnet block 26,502,249, built by Titan. A swap of 5.88 WETH (about $10,000) at position 70, filled through Tempest, paid 9,974.996 USDC against 9,966.677 from Uniswap’s best pool.</p>
      </section>

      <section className="mt-12">
        <Reveal>
          <SectionHead title="Live quotes" />
          <div className="mt-4"><LiveStrip /></div>
        </Reveal>
      </section>

      <section className="mt-12">
        <Reveal>
          <SectionHead title="How it works" />
          <div className="grid gap-4 mt-4 md:grid-cols-3">
            {STEPS.map(([h, p], i) => (
              <div key={h} className="card panelpad">
                <div className="mono c-cyan text-[12px] tracking-widest mb-1">{i + 1}</div>
                <h3 className="font-bold text-[18px] tracking-tight">{h}</h3>
                <p className="mut text-[14px] leading-relaxed mt-2">{p}</p>
              </div>
            ))}
          </div>
        </Reveal>
      </section>
    </div>
  )
}
