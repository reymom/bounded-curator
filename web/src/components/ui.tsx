import { useEffect, useRef, useState, type ReactNode } from 'react'

export function Reveal({ children, className = '', id }: { children: ReactNode; className?: string; id?: string }) {
  const ref = useRef<HTMLDivElement>(null)
  useEffect(() => {
    const el = ref.current
    if (!el) return
    const show = () => el.classList.add('vis')
    const io = new IntersectionObserver(
      (es) => es.forEach((e) => { if (e.isIntersecting) { show(); io.unobserve(el) } }),
      { threshold: 0.06, rootMargin: '0px 0px -8% 0px' },
    )
    io.observe(el)
    // Safety net: never leave a section hidden (anchor jumps, odd viewports).
    const t = setTimeout(show, 2500)
    return () => { io.disconnect(); clearTimeout(t) }
  }, [])
  return (
    <div ref={ref} id={id} className={'reveal ' + className}>
      {children}
    </div>
  )
}

export function SectionHead({ num, eyebrow, title, badge }: { num: string; eyebrow: string; title: ReactNode; badge?: ReactNode }) {
  return (
    <div className="flex items-start justify-between gap-3 flex-wrap">
      <div>
        <div className="flex items-baseline gap-3">
          <span className="sect-num">{num}</span>
          <span className="eyebrow">{eyebrow}</span>
        </div>
        <h2 className="font-bold tracking-tight text-[26px] sm:text-[34px] leading-tight mt-1">{title}</h2>
      </div>
      {badge}
    </div>
  )
}

// Small sparkline. `values` is a cumulative series; flat when there is no history.
export function Spark({ values, color }: { values: number[]; color: string }) {
  const W = 92, H = 30
  const pts = values.length >= 2 ? values : [0, values[0] ?? 0]
  const max = Math.max(...pts, 1)
  const min = Math.min(...pts, 0)
  const span = max - min || 1
  const step = W / (pts.length - 1)
  const coords = pts.map((v, i) => `${(i * step).toFixed(1)},${(H - 3 - ((v - min) / span) * (H - 6)).toFixed(1)}`)
  const line = coords.join(' ')
  const last = coords[coords.length - 1].split(',')
  return (
    <svg viewBox={`0 0 ${W} ${H}`} className="absolute bottom-4 right-4 w-[38%] h-[30px] opacity-80" aria-hidden="true">
      <polyline points={`0,${H} ${line} ${W},${H}`} fill={color} opacity="0.12" stroke="none" />
      <polyline points={line} fill="none" stroke={color} strokeWidth="1.6" />
      <circle cx={last[0]} cy={last[1]} r="2" fill={color} />
    </svg>
  )
}

export function Loading({ label = 'reading mainnet' }: { label?: string }) {
  return (
    <div className="flex items-center gap-2 mono text-[11px] mut py-6 justify-center">
      <span className="dot dotpulse" /> {label} <span className="blink" />
    </div>
  )
}

export function useTheme(): [string, () => void] {
  const [theme, setTheme] = useState<string>(() => document.documentElement.getAttribute('data-theme') || 'dark')
  const toggle = () => {
    setTheme((t) => {
      const next = t === 'dark' ? 'light' : 'dark'
      document.documentElement.setAttribute('data-theme', next)
      return next
    })
  }
  return [theme, toggle]
}
