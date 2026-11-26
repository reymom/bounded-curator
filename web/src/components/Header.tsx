import { useEffect, useState } from 'react'
import { fmtInt } from '../lib/format'
import { routeHref, type Route } from '../lib/router'

const NAV: Array<[Route, string]> = [
  ['home', 'Home'],
  ['block', 'The block'],
  ['limits', 'The limits'],
  ['oct-29', '29 October'],
  ['trades', 'Trades'],
  ['try', 'Try it'],
  ['swap', 'Swap'],
  ['live', 'Live'],
  ['results', 'Results'],
]

export function Header({ route, latestBlock, theme, onToggle }: { route: Route; latestBlock: bigint; theme: string; onToggle: () => void }) {
  const [open, setOpen] = useState(false)
  useEffect(() => { setOpen(false) }, [route])
  return (
    <header className="sticky top-0 z-50 border-b border-line" style={{ background: 'color-mix(in srgb, var(--sub) 88%, transparent)', backdropFilter: 'blur(12px)' }}>
      <div className="wrap flex items-center gap-4 xl:gap-6 h-[64px]">
        <a href={routeHref('home')} className="flex items-center gap-2.5 font-extrabold text-[18px] tracking-tight whitespace-nowrap">
          <svg viewBox="0 0 32 34" className="w-[26px] h-[28px] c-cyan" fill="none" stroke="currentColor" strokeWidth="2.1" aria-hidden="true">
            <path d="m16 2 13 7.5v15L16 32 3 24.5v-15z" />
            <path d="m3 9.5 13 7.6 13-7.6M16 17v15M9 6l14 8v8l-7 4-7-4v-8l7-4" />
          </svg>
          Bounded Curator
        </a>
        <nav className="hidden md:flex items-center gap-4 xl:gap-6 h-full mono text-[11px] uppercase tracking-wider mut" aria-label="Pages">
          {NAV.map(([r, label]) => (
            <a key={r} href={routeHref(r)} aria-current={route === r ? 'page' : undefined}
              className={'h-full grid items-center border-b-2 transition-colors whitespace-nowrap ' + (route === r ? 'c-cyan border-cyan' : 'border-transparent hover:c-cyan')}>
              {label}
            </a>
          ))}
        </nav>
        <div className="ml-auto flex items-center gap-3">
          <span className="badge hidden lg:inline-flex"><i className="dot dotpulse" /> mainnet <span className="c-cyan">{latestBlock ? fmtInt(latestBlock) : '…'}</span></span>
          <button className="btn !py-1.5 !px-3 text-[15px]" onClick={onToggle} aria-label="Toggle light and dark theme" title="Toggle theme">
            {theme === 'dark' ? '☼' : '☾'}
          </button>
          <button className="btn !py-1.5 !px-3 text-[13px] md:hidden" onClick={() => setOpen((o) => !o)} aria-expanded={open} aria-label="Open the page menu">
            {open ? '✕' : '☰'}
          </button>
        </div>
      </div>
      {open && (
        <nav className="md:hidden border-t border-line" style={{ background: 'var(--sub)' }} aria-label="Pages">
          <div className="wrap py-2 grid">
            {NAV.map(([r, label]) => (
              <a key={r} href={routeHref(r)} aria-current={route === r ? 'page' : undefined}
                className={'mono text-[12px] uppercase tracking-wider py-2.5 border-b border-line last:border-0 ' + (route === r ? 'c-cyan' : 'mut')}>
                {label}
              </a>
            ))}
          </div>
        </nav>
      )}
    </header>
  )
}
