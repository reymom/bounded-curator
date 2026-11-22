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

// Known routers, keyed by lowercase address. Order matters only for display.
export const ROUTERS: Record<string, string> = {
  '0x888888888889758f76e7103c6cbf23abbf58f946': 'Pendle router',
  '0x8feab81d36e7576107d5de0758c1b839be31b4f6': 'DexRouter',
  '0x6131b5fae19ea4f9d964eac0408e4408b66337b5': 'KyberSwap router',
  '0x111111125421ca6dc452d289314280a0f8842a65': '1inch router',
  '0x66a9893cc07d91d95644aedd05d03f95e1dba8af': 'Uniswap Universal Router',
}

export const isPlaceholderKey = /^0x0+$/.test(config.curatorKey)
