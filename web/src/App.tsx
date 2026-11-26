import { useTheme } from './components/ui'
import { useHashRoute } from './lib/router'
import { Header } from './components/Header'
import { HomePage } from './components/HomePage'
import { SwapPage } from './components/SwapPage'
import { ResultsPage } from './components/ResultsPage'
import { Footer } from './components/Footer'

export default function App() {
  const [theme, toggleTheme] = useTheme()
  const route = useHashRoute()
  return (
    <div className="min-h-screen">
      <Header route={route} theme={theme} onToggle={toggleTheme} />
      <main className="wrap pb-8">
        {route === 'home' && <HomePage />}
        {route === 'results' && <ResultsPage />}
        {route === 'swap' && <SwapPage />}
      </main>
      <Footer />
    </div>
  )
}
