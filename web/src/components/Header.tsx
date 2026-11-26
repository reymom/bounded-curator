import { routeHref, type Route } from '../lib/router'

const NAV: Array<[Route, string]> = [
  ['home', 'Home'],
  ['results', 'Results'],
  ['swap', 'Swap'],
]

export function Header({ route, theme, onToggle }: { route: Route; theme: string; onToggle: () => void }) {
  return (
    <header className="sticky top-0 z-50 border-b border-line" style={{ background: 'color-mix(in srgb, var(--sub) 88%, transparent)', backdropFilter: 'blur(12px)' }}>
      <div className="wrap flex items-center gap-4 sm:gap-8 h-[60px]">
        <a href={routeHref('home')} className="flex items-center gap-2.5 font-extrabold text-[17px] tracking-tight whitespace-nowrap">
          <svg viewBox="0 0 32 34" className="w-[24px] h-[26px] c-cyan" fill="none" stroke="currentColor" strokeWidth="2.1" aria-hidden="true">
            <path d="m16 2 13 7.5v15L16 32 3 24.5v-15z" />
            <path d="m3 9.5 13 7.6 13-7.6M16 17v15M9 6l14 8v8l-7 4-7-4v-8l7-4" />
          </svg>
          <span className="hidden min-[400px]:inline">Bounded Curator</span>
        </a>
        <nav className="flex items-center gap-5 sm:gap-7 h-full mono text-[12px] uppercase tracking-wider mut ml-auto sm:ml-0" aria-label="Pages">
          {NAV.map(([r, label]) => (
            <a key={r} href={routeHref(r)} aria-current={route === r ? 'page' : undefined}
              className={'h-full grid items-center border-b-2 transition-colors whitespace-nowrap ' + (route === r ? 'c-cyan border-cyan' : 'border-transparent hover:c-cyan')}>
              {label}
            </a>
          ))}
        </nav>
        <div className="sm:ml-auto flex items-center">
          <button className="btn !py-1.5 !px-3 text-[15px]" onClick={onToggle} aria-label="Toggle light and dark theme" title="Toggle theme">
            {theme === 'dark' ? '☼' : '☾'}
          </button>
        </div>
      </div>
    </header>
  )
}
