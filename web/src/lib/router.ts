import { useEffect, useState } from 'react'

// Hash routes so any static host serves the site without rewrite rules.
export const ROUTES = ['home', 'block', 'limits', 'oct-29', 'trades', 'try', 'swap', 'live', 'results'] as const
export type Route = (typeof ROUTES)[number]

export const routeHref = (r: Route): string => (r === 'home' ? '#/' : '#/' + r)

export function routeFromHash(hash: string): Route {
  const h = hash.replace(/^#\/?/, '').split('?')[0].replace(/\/+$/, '')
  return (ROUTES as readonly string[]).includes(h) ? (h as Route) : 'home'
}

export function useHashRoute(): Route {
  const [route, setRoute] = useState<Route>(() => routeFromHash(window.location.hash))
  useEffect(() => {
    const onHash = () => {
      setRoute(routeFromHash(window.location.hash))
      // New page, start at the top. Instant: the CSS smooth scroll is for anchors.
      window.scrollTo({ top: 0, behavior: 'instant' })
    }
    window.addEventListener('hashchange', onHash)
    return () => window.removeEventListener('hashchange', onHash)
  }, [])
  return route
}
