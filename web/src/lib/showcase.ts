// Types for public/data/showcase.json — the values measured off-site.
// Each section's `source` field in the JSON records how it was measured.
// A null is a value that does not exist or was not measured: render "—".

export interface ShowcaseMaker {
  id: string
  address: string
  woken: boolean | null
  wakeUsdcOut?: number | null
  price: number | null
  bid?: number | null
  ask?: number | null
  usedInReference: boolean | null
  noQuote?: string
}

export interface OtherReferenceVenue {
  id: string
  address: string
  woken: boolean
  price: number | null
  usedInReference: boolean
  noQuote?: string
}

export interface ShowcaseBlock {
  number: number
  builder: string
  timeUtc?: string
  reference: boolean
  result: string
  txIndex?: number
  endOfBlockRead?: { formed: boolean; venuesUsed: number; minVenues: number }
  keeperBundle?: string
}

export interface ReplayMaker {
  id: string
  address: string
  quoted: boolean
  price: number | null
  bid?: number | null
  ask?: number | null
  usedInReference?: boolean
  noQuote?: string
}

export interface ReplaySwap {
  soldWeth: number
  toMaker: string
  bestQuoteUsdc: number
  floorUsdc: number
  receivedUsdc: number
  vsMidBps: number
}

export interface ReplayExit {
  paidInUsdc: number
  paidInWeth: number
  withdrawnUsdc: number
  withdrawnWeth: number
  sharesLeft: number
}

export interface ReplayBlock {
  block: number
  builder?: string
  timeUtc: string
  makersQuoting: number
  makersTotal: number
  referencePrice: number | null
  referencePriceNote?: string
  bestBid?: number | null
  bestAsk?: number | null
  uniswapV3Price?: number | null
  uniswapV3VsLastReferenceBps?: number | null
  result: string
  swap?: ReplaySwap
  refusals?: Array<{ intent: string; refused: string }>
  exit?: ReplayExit
  makers?: ReplayMaker[]
}

export interface Showcase {
  doorbell: {
    dateUtc?: string
    signedAtBlock: number
    signedAtUtc?: string
    blocks: ShowcaseBlock[]
    executedBlock: number
    tx?: string
    gasEth: number
    gasUsed?: number
    wakeEachWeth: number
    wakeEachUsd: number
    makers: ShowcaseMaker[]
    otherReferenceVenues?: OtherReferenceVenue[]
    makersWoken: number
    makersTotal: number
    referenceVenuesTotal?: number
    venuesQuoting?: number
    venuesUsed?: number
    referencePrice: number | null
    bestBid?: number | null
    bestAsk?: number | null
    referenceRule?: { baseAmountWeth: number; maxDeviationBps: number; minVenues: number }
    source?: string
  }
  probes: {
    plainRead: { hits: number; of: number; label: string; date?: string; source?: string }
    doorbellTitan: { hits: number; of: number; label: string; source?: string }
  }
  replay29Oct: {
    context: string
    before: ReplayBlock
    after: ReplayBlock
    source?: string
  }
  mainPool: {
    label: string
    lpNetLossUsdPerDay: number
    method: string
    pool?: string
    poolAddress?: string
    source?: string
  }
  limits: Array<{ name: string; value: string }>
  guarantee: string
}

let cached: Showcase | null = null
export async function loadShowcase(): Promise<Showcase | null> {
  if (cached) return cached
  try {
    const res = await fetch('./data/showcase.json')
    if (!res.ok) return null
    cached = (await res.json()) as Showcase
    return cached
  } catch {
    return null
  }
}
