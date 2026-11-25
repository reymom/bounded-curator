import { encodeAbiParameters, encodeFunctionData, parseAbi, type Hex } from 'viem'
import { config, swapConfig, type Address } from '../config'

export type PoolKey = { currency0: Address; currency1: Address; fee: number; tickSpacing: number; hooks: Address }

export const poolKeyFor = (hooks: Address): PoolKey => ({
  currency0: config.currency0.address,
  currency1: config.currency1.address,
  fee: swapConfig.poolFee,
  tickSpacing: swapConfig.tickSpacing,
  hooks,
})

const POOL_KEY = {
  type: 'tuple',
  components: [
    { name: 'currency0', type: 'address' },
    { name: 'currency1', type: 'address' },
    { name: 'fee', type: 'uint24' },
    { name: 'tickSpacing', type: 'int24' },
    { name: 'hooks', type: 'address' },
  ],
} as const

// V4_SWAP actions: SWAP_EXACT_IN_SINGLE, SETTLE_ALL, TAKE_ALL.
export const V4_ACTIONS: Hex = '0x060c0f'
export const V4_SWAP_COMMAND: Hex = '0x10'

export const routerAbi = parseAbi(['function execute(bytes commands, bytes[] inputs, uint256 deadline) payable'])

// The single input of the V4_SWAP command.
export function encodeV4SwapInput(key: PoolKey, zeroForOne: boolean, amountIn: bigint, minOut: bigint): Hex {
  const tokenIn = zeroForOne ? key.currency0 : key.currency1
  const tokenOut = zeroForOne ? key.currency1 : key.currency0
  const p0 = encodeAbiParameters(
    [{ type: 'tuple', components: [
      { name: 'poolKey', ...POOL_KEY },
      { name: 'zeroForOne', type: 'bool' },
      { name: 'amountIn', type: 'uint128' },
      { name: 'amountOutMinimum', type: 'uint128' },
      { name: 'hookData', type: 'bytes' },
    ] }],
    [{ poolKey: key, zeroForOne, amountIn, amountOutMinimum: minOut, hookData: '0x' }],
  )
  const p1 = encodeAbiParameters([{ type: 'address' }, { type: 'uint256' }], [tokenIn, amountIn])
  const p2 = encodeAbiParameters([{ type: 'address' }, { type: 'uint256' }], [tokenOut, minOut])
  return encodeAbiParameters([{ type: 'bytes' }, { type: 'bytes[]' }], [V4_ACTIONS, [p0, p1, p2]])
}

// Calldata of Universal Router execute(commands, inputs, deadline).
export function encodeSwapCalldata(key: PoolKey, zeroForOne: boolean, amountIn: bigint, minOut: bigint, deadline: bigint): Hex {
  return encodeFunctionData({
    abi: routerAbi,
    functionName: 'execute',
    args: [V4_SWAP_COMMAND, [encodeV4SwapInput(key, zeroForOne, amountIn, minOut)], deadline],
  })
}
