import { fmt, fmtInt, money, EM } from '../lib/format'
import { tradeTotals } from '../lib/trades'
import type { LiveData } from '../hooks/useLiveData'
import { routeHref, type Route } from '../lib/router'
import { Hero } from './Hero'

interface LinkCard {
  route: Route
  title: string
  number: string
  color: string
  line: string
}

export function HomePage({ data, ready }: { data: LiveData; ready: boolean }) {
  const { counters, trades, showcase, vault } = data
  const totals = tradeTotals(trades)
  const extCount = trades.filter((t) => !t.isOwn).length
  const probes = showcase?.probes.doorbellTitan
  const after = showcase?.replay29Oct.after
  const num = (v: string) => (ready ? v : '…')
  const intentWord = counters.executed === 1 ? 'intent' : 'intents'
  const tradeWord = extCount === 1 ? 'trade' : 'trades'

  const cards: LinkCard[] = [
    {
      route: 'block',
      title: 'The block you can’t see',
      number: probes ? `${probes.hits} / ${probes.of}` : EM,
      color: 'c-amber',
      line: probes ? `${probes.hits} of ${probes.of} Titan blocks had the makers’ price with the wake sales` : 'Titan blocks with the makers’ price',
    },
    {
      route: 'limits',
      title: 'The limits',
      number: num(fmtInt(counters.executed)),
      color: 'c-lime',
      line: `${num(fmtInt(counters.executed))} ${intentWord} executed, ${num(fmtInt(counters.refused))} refused, ${num(money(counters.stolenUsd))} stolen`,
    },
    {
      route: 'oct-29',
      title: '29 October',
      number: after ? `${after.makersQuoting} / ${after.makersTotal}` : EM,
      color: 'c-red',
      line: after ? `${after.makersQuoting} of ${after.makersTotal} makers quoting; every rebalance refused; the LP withdrew everything` : 'the night the reference disappeared',
    },
    {
      route: 'trades',
      title: 'Who trades with the vault',
      number: num(fmtInt(extCount)),
      color: 'c-cyan',
      line: `${num(fmtInt(extCount))} ${tradeWord} routed by aggregators; LPs’ result ${totals.lp != null ? num(money(totals.lp)) : EM}`,
    },
    {
      route: 'try',
      title: 'Try it',
      number: vault ? fmt(vault.price) : '…',
      color: 'c-cyan',
      line: 'Sign an intent with the curator key and see the hook’s verdict',
    },
  ]

  return (
    <>
      <Hero vault={vault} events={data.events} counters={counters} ready={ready} />

      <div className="grid sm:grid-cols-2 lg:grid-cols-5 gap-3 mt-4">
        {cards.map((c) => (
          <a key={c.route} href={routeHref(c.route)} className="card p-4 block transition-colors hover:border-cyan">
            <div className="flex items-center justify-between gap-2">
              <span className="label">{c.title}</span>
              <span className="c-cyan mono text-[13px]">→</span>
            </div>
            <div className={'mono font-semibold text-[24px] mt-3 ' + c.color}>{c.number}</div>
            <div className="mut text-[12px] leading-relaxed mt-1.5">{c.line}</div>
          </a>
        ))}
      </div>

      <div className="card panelpad mt-4">
        <div className="label mb-4">How it works · three lines</div>
        <div className="space-y-4 text-[13.5px] leading-relaxed mut">
          <p><span className="mono c-cyan mr-2">1</span>LPs deposit USDC + WETH. The vault keeps everything in one concentrated position in its own ETH/USDC pool.</p>
          <p><span className="mono c-cyan mr-2">2</span>The curator signs intents. The hook checks each one against market makers’ quotes in the same block; the vault sells about $0.09 to each maker in the same transaction so that their quotes land.</p>
          <p><span className="mono c-cyan mr-2">3</span>When an intent is outside the limits the hook refuses it. LPs withdraw in any block without anyone’s permission.</p>
        </div>
      </div>
    </>
  )
}
