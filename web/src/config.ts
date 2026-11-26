// Every address and constant the site reads lives here.
export type Address = `0x${string}`

export const config = {
  chainId: 1,
  // The hook of the pool. The final hook is swapped in here and nowhere else.
  hook: '0x1Ad15C862bc534F0C82bE4D3f18fAc6cf85f6888' as Address,
  // Public RPCs that answer from a browser (CORS) for eth_blockNumber, eth_call and eth_call with a state override.
  // Tried in this order by the fallback transport. `?rpc=https://a,https://b` in the page URL replaces the list.
  rpcs: [
    'https://ethereum-rpc.publicnode.com',
    'https://rpc.mevblocker.io',
    'https://eth.drpc.org',
    'https://eth.blockrazor.xyz',
    'https://gateway.tenderly.co/public/mainnet',
    'https://eth-mainnet.public.blastapi.io',
    'https://1rpc.io/eth',
  ],
  currency0: { symbol: 'USDC', address: '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48' as Address, decimals: 6 },
  currency1: { symbol: 'WETH', address: '0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2' as Address, decimals: 18 },
  etherscan: 'https://etherscan.io',
  github: 'https://github.com/reymom/bounded-curator',
  referenceContract: '0xF7372E7D53711f837579a5a917a7E7cB33bF3195' as Address,
} as const

export const swapConfig = {
  titan: 'https://eu.data.titanbuilder.xyz/data',
  genesis: 1606824023,
  slotSeconds: 12,
  v4Quoter: '0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203',
  v3Quoter: '0x61fFE014bA17989E743c5F6cB21bF9697530B21e',
  universalRouter: '0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af',
  permit2: '0x000000000022D473030F116dDEE9F6B43aC78BA3',
  poolFee: 500,
  tickSpacing: 10,
  v3Fees: [500, 100],
  defaultSlippageBps: 50,
} as const

const query = (): URLSearchParams => {
  if (typeof window === 'undefined') return new URLSearchParams()
  const raw = window.location.search + (window.location.hash.includes('?') ? '&' + window.location.hash.split('?')[1] : '')
  return new URLSearchParams(raw.replace(/^\?/, ''))
}

// The RPC list in use: the page URL can replace it, for tests.
export function rpcList(): string[] {
  const v = query().get('rpc')
  const list = v ? v.split(',').map((s) => s.trim()).filter((s) => /^https?:\/\//.test(s)) : []
  return list.length ? list : [...config.rpcs]
}

// The hook the page uses: `?hook=0x...` in the query string (before or after the hash), else the configured one.
export function selectedHook(): Address {
  const v = query().get('hook')
  return v && /^0x[0-9a-fA-F]{40}$/.test(v) ? (v as Address) : config.hook
}
