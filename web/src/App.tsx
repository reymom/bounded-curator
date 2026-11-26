import { useLiveData } from './hooks/useLiveData'
import { useTheme } from './components/ui'
import { useHashRoute } from './lib/router'
import { Header } from './components/Header'
import { HomePage } from './components/HomePage'
import { BlockSection } from './components/BlockSection'
import { LeashSection } from './components/LeashSection'
import { Replay } from './components/Replay'
import { TradesSection } from './components/TradesSection'
import { Console } from './components/Console'
import { SwapPage } from './components/SwapPage'
import { LivePage } from './components/LivePage'
import { ResultsPage } from './components/ResultsPage'
import { Footer } from './components/Footer'
import { blockTime } from './lib/format'

export default function App() {
  // One shared data provider for every page: switching routes does not refetch.
  const data = useLiveData()
  const [theme, toggleTheme] = useTheme()
  const route = useHashRoute()
  const ready = data.status === 'ready'

  return (
    <div className="min-h-screen">
      <Header route={route} latestBlock={data.latestBlock} theme={theme} onToggle={toggleTheme} />
      <main className="wrap pb-8">
        <div className="flex items-center justify-between gap-3 flex-wrap mt-5 mb-1">
          <span className="label">
            <span className="inline-flex gap-[2px] items-end mr-2 align-middle">
              <i className="bg-cyan w-[3px] h-[7px] inline-block" /><i className="bg-cyan w-[3px] h-[11px] inline-block" /><i className="bg-cyan w-[3px] h-[15px] inline-block" />
            </span>
            Vault status <span className="dim">/</span> ETH–USDC
          </span>
          <span className="label flex items-center gap-3">
            {data.refreshing ? <span className="c-amber">refreshing…</span> : data.lastUpdate ? <span>updated {blockTime(data.lastUpdate / 1000)}</span> : null}
            <button className="small" onClick={data.refresh} disabled={data.refreshing}>⟳ refresh</button>
          </span>
        </div>

        {data.status === 'error' && !data.events && (
          <div className="card panelpad mt-4 text-center">
            <div className="mono c-red text-[13px] mb-2">Could not reach mainnet.</div>
            <div className="mut text-[12.5px] mb-4">{data.error ?? 'The RPC did not respond.'} The site reads everything live in your browser — no backend.</div>
            <button className="btn btn-hot" onClick={data.refresh}>⟳ retry</button>
          </div>
        )}

        {data.error && data.events && (
          <div className="note mt-2 c-amber">last refresh failed ({data.error}) — showing the last good read, retrying quietly.</div>
        )}

        {route === 'home' && <HomePage data={data} ready={ready} />}
        {route === 'block' && <BlockSection blocks={data.blocks} showcase={data.showcase} venues={data.venues} />}
        {route === 'limits' && <LeashSection series={data.series} events={data.events} vault={data.vault} deployTime={data.deployTime} showcase={data.showcase} ready={ready} />}
        {route === 'oct-29' && <Replay showcase={data.showcase} />}
        {route === 'trades' && <TradesSection trades={data.trades} vault={data.vault} showcase={data.showcase} counters={data.counters} ready={ready} />}
        {route === 'try' && <Console vault={data.vault} venues={data.venues} latestBlock={data.latestBlock} />}
        {route === 'swap' && <SwapPage />}
        {route === 'live' && <LivePage />}
        {route === 'results' && <ResultsPage />}
      </main>
      <Footer counters={data.counters} />
    </div>
  )
}
