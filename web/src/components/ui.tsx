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

export function SectionHead({ title, right }: { title: ReactNode; right?: ReactNode }) {
  return (
    <div className="flex items-baseline justify-between gap-3 flex-wrap">
      <h2 className="font-bold tracking-tight text-[26px] sm:text-[32px] leading-tight">{title}</h2>
      {right}
    </div>
  )
}

// Where a live number comes from: a small dot with a tooltip when live, a grey label when it is the committed snapshot.
export function Source({ live, block }: { live: boolean; block: number | null }) {
  if (block === null) return null
  const text = (live ? 'live, block ' : 'snapshot, block ') + block.toLocaleString('en-US')
  return live
    ? <span className="inline-flex items-center gap-1.5 mono text-[10.5px] mut" title={text}><i className="dot" /> {text}</span>
    : <span className="mono text-[10.5px] dim" title="The live read failed, so this is the last saved quote">{text}</span>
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
