// Every address and constant the site reads lives here.
export const config = {
  chainId: 1,
  rpc: 'https://ethereum-rpc.publicnode.com',
  binance: 'https://api.binance.com/api/v3/klines',
  hook: '0x21d478D40e5DF9b22AEf0559F82eA0F5f6c66800',
  helper: '0xf89cBe92A34efbAaE3855e76d609b845AA7C90Ba',
  priceReference: '0x034e11d2edE32c789AD6BB6Bc325700f67AfD3cb',
  poolManager: '0x000000000004444c5dc75cB358380D2e3dE08A90',
  stateView: '0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227',
  poolId: '0x44bff8629c90c051ceb7cc3f35bb812f359577418d3f613f879960a0d0ff4b89',
  deployBlock: 26470900n,
  currency0: { symbol: 'USDC', address: '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48', decimals: 6 },
  currency1: { symbol: 'WETH', address: '0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2', decimals: 18 },
  poolFee: 500, // 0.05%, tick spacing read from poolKey()
  // Placeholder until launch: 64 zeros. The UI labels it "published at launch".
  // Zero is not a valid secp256k1 scalar, so the console signs with a labelled
  // stand-in derived from it; the hook refuses that as "not the curator's key".
  curatorKey: ('0x' + '0'.repeat(64)) as `0x${string}`,
  refreshMs: 60_000,
  logChunk: 5000n,
  etherscan: 'https://etherscan.io',
  github: 'https://github.com/bounded-curator',
} as const

export type Address = `0x${string}`

// The swap page. The pool is USDC/WETH, fee 500, tick spacing 10, with the vault as its hook.
// Vault 2.1 is not deployed yet: until it is, the page points at the live vault 2 hook. `?hook=0x...`
// in the page URL overrides either, so one build can point at 2.1 later.
export const VAULT_2_HOOK: Address = '0xE5cdD7431Cf1395AE287c2BE1876b76d14322888'
// Placeholder: set to the 2.1 vault's address once it is deployed (all zeros means not deployed).
export const VAULT_2_1_HOOK: Address = '0x1Ad15C862bc534F0C82bE4D3f18fAc6cf85f6888'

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

export function defaultHook(): Address {
  return /^0x0+$/.test(VAULT_2_1_HOOK) ? VAULT_2_HOOK : VAULT_2_1_HOOK
}

// The hook the page uses: `?hook=0x...` in the query string (before or after the hash), else the default.
export function selectedHook(): Address {
  const raw = window.location.search + (window.location.hash.includes('?') ? '&' + window.location.hash.split('?')[1] : '')
  const v = new URLSearchParams(raw.replace(/^\?/, '')).get('hook')
  return v && /^0x[0-9a-fA-F]{40}$/.test(v) ? (v as Address) : defaultHook()
}

// Known routers, keyed by lowercase address. Order matters only for display.
export const ROUTERS: Record<string, string> = {
  '0x888888888889758f76e7103c6cbf23abbf58f946': 'Pendle router',
  '0x8feab81d36e7576107d5de0758c1b839be31b4f6': 'DexRouter',
  '0x6131b5fae19ea4f9d964eac0408e4408b66337b5': 'KyberSwap router',
  '0x111111125421ca6dc452d289314280a0f8842a65': '1inch router',
  '0x66a9893cc07d91d95644aedd05d03f95e1dba8af': 'Uniswap Universal Router',
}

export const isPlaceholderKey = /^0x0+$/.test(config.curatorKey)
