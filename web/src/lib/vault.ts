import { parseAbi } from 'viem'
import { client, withRetry } from './rpc'
import { config } from '../config'

const stateViewAbi = parseAbi([
  'function getSlot0(bytes32 id) view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee)',
])
const hookReadAbi = parseAbi([
  'function poolKey() view returns ((address currency0, address currency1, uint24 fee, int24 tickSpacing, address hooks))',
  'function idleBalances() view returns (uint256 idle0, uint256 idle1)',
  'function nonce() view returns (uint256)',
  'function curator() view returns (address)',
  'function totalSupply() view returns (uint256)',
  'function tickLower() view returns (int24)',
  'function tickUpper() view returns (int24)',
  'function positionLiquidity() view returns (uint128)',
])
const H = config.hook

export interface VaultState {
  tick: number
  sqrtPriceX96: bigint
  price: number // USDC per ETH, from the pool tick
  tickLower: number
  tickUpper: number
  liquidity: bigint
  tickSpacing: number
  // position token amounts (raw)
  pos0: number
  pos1: number
  idle0: bigint
  idle1: bigint
  // human amounts
  usdc: number
  weth: number
  valueUsd: number
  rangeLowerPrice: number
  rangeUpperPrice: number
  nonce: bigint
  curator: string
  totalSupply: bigint
}

export const priceFromTick = (tick: number): number => 1e12 / Math.pow(1.0001, tick)

// Standard concentrated-liquidity amounts for a position, in raw token units.
export function positionAmounts(liquidity: bigint, tickLower: number, tickUpper: number, tick: number) {
  const L = Number(liquidity)
  const sqrtA = Math.pow(1.0001, tickLower / 2)
  const sqrtB = Math.pow(1.0001, tickUpper / 2)
  const sqrtP = Math.pow(1.0001, tick / 2)
  let raw0 = 0
  let raw1 = 0
  if (sqrtP <= sqrtA) {
    raw0 = L * (1 / sqrtA - 1 / sqrtB)
  } else if (sqrtP >= sqrtB) {
    raw1 = L * (sqrtB - sqrtA)
  } else {
    raw0 = L * (1 / sqrtP - 1 / sqrtB)
    raw1 = L * (sqrtP - sqrtA)
  }
  return { raw0, raw1 }
}

export async function readVaultState(latestDetail?: { tickLower: number; tickUpper: number; liquidity: bigint }): Promise<VaultState> {
  return withRetry(async () => {
    const [slot0, poolKey, idle, nonce, curator, totalSupply] = await Promise.all([
      client.readContract({ address: config.stateView, abi: stateViewAbi, functionName: 'getSlot0', args: [config.poolId] }),
      client.readContract({ address: H, abi: hookReadAbi, functionName: 'poolKey' }),
      client.readContract({ address: H, abi: hookReadAbi, functionName: 'idleBalances' }),
      client.readContract({ address: H, abi: hookReadAbi, functionName: 'nonce' }),
      client.readContract({ address: H, abi: hookReadAbi, functionName: 'curator' }),
      client.readContract({ address: H, abi: hookReadAbi, functionName: 'totalSupply' }),
    ])
    const tick = Number(slot0[1])
    const price = priceFromTick(tick)

    // Range comes from the latest RebalanceDetail event; fall back to the hook's
    // own getters when no event has been seen yet.
    let tickLower: number, tickUpper: number, liquidity: bigint
    if (latestDetail) {
      tickLower = latestDetail.tickLower
      tickUpper = latestDetail.tickUpper
      liquidity = latestDetail.liquidity
    } else {
      const [tl, tu, liq] = await Promise.all([
        client.readContract({ address: H, abi: hookReadAbi, functionName: 'tickLower' }),
        client.readContract({ address: H, abi: hookReadAbi, functionName: 'tickUpper' }),
        client.readContract({ address: H, abi: hookReadAbi, functionName: 'positionLiquidity' }),
      ])
      tickLower = Number(tl)
      tickUpper = Number(tu)
      liquidity = liq
    }

    const { raw0, raw1 } = positionAmounts(liquidity, tickLower, tickUpper, tick)
    const idle0 = idle[0]
    const idle1 = idle[1]
    const usdc = raw0 / 1e6 + Number(idle0) / 1e6
    const weth = raw1 / 1e18 + Number(idle1) / 1e18
    const valueUsd = usdc + weth * price

    return {
      tick,
      sqrtPriceX96: slot0[0],
      price,
      tickLower,
      tickUpper,
      liquidity,
      tickSpacing: Number(poolKey.tickSpacing),
      pos0: raw0,
      pos1: raw1,
      idle0,
      idle1,
      usdc,
      weth,
      valueUsd,
      // USDC is currency0, so price = 1e12 / 1.0001^tick falls as the tick rises:
      // the lower tick is the upper price bound and vice versa.
      rangeLowerPrice: priceFromTick(tickUpper),
      rangeUpperPrice: priceFromTick(tickLower),
      nonce,
      curator,
      totalSupply,
    }
  })
}
