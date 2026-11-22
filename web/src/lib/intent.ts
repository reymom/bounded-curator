import { encodeFunctionData, decodeErrorResult, keccak256, toBytes, parseAbi, type Hex } from 'viem'
import { privateKeyToAccount } from 'viem/accounts'
import { client, rawCall } from './rpc'
import { config, isPlaceholderKey } from '../config'
import { reasonInfo, NAMED_ERRORS } from './reasons'
import hookAbi from '../abi/hook.json'

const domainAbi = parseAbi([
  'function eip712Domain() view returns (bytes1 fields, string name, string version, uint256 chainId, address verifyingContract, bytes32 salt, uint256[] extensions)',
])

export interface Intent {
  tickLower: number
  tickUpper: number
  boundMode: number // 0 = Centre, 1 = Inside
  maxDeviationBps: number
  swapZeroForOne: boolean
  swapAmountIn: bigint
  maxShortfallBps: number
  deadline: bigint
  nonce: bigint
}

export const intentTypes = {
  RebalanceIntent: [
    { name: 'tickLower', type: 'int24' },
    { name: 'tickUpper', type: 'int24' },
    { name: 'boundMode', type: 'uint8' },
    { name: 'maxDeviationBps', type: 'uint16' },
    { name: 'swapZeroForOne', type: 'bool' },
    { name: 'swapAmountIn', type: 'uint256' },
    { name: 'maxShortfallBps', type: 'uint16' },
    { name: 'deadline', type: 'uint48' },
    { name: 'nonce', type: 'uint256' },
  ],
} as const

export interface Domain {
  name: string
  version: string
  chainId: number
  verifyingContract: `0x${string}`
}

export async function readDomain(): Promise<Domain> {
  const d = await client.readContract({ address: config.hook, abi: domainAbi, functionName: 'eip712Domain' })
  return { name: d[1], version: d[2], chainId: Number(d[3]), verifyingContract: d[4] }
}

// The published key is 64 zeros until launch — not a valid secp256k1 scalar.
// Sign with a deterministic, clearly-labelled stand-in derived from it; the hook
// refuses that signature as "not the curator's key", which is the honest verdict.
const standInKey = keccak256(toBytes('bounded-curator:placeholder-signer'))
export const signer = privateKeyToAccount(isPlaceholderKey ? standInKey : config.curatorKey)
export const signerIsStandIn = isPlaceholderKey

export async function signIntent(intent: Intent, domain: Domain): Promise<Hex> {
  // EIP-712 maps uint48 to a JS number; the ABI encoding keeps it a bigint.
  return signer.signTypedData({
    domain,
    types: intentTypes,
    primaryType: 'RebalanceIntent',
    message: { ...intent, deadline: Number(intent.deadline) },
  })
}

export const priceToTick = (price: number, spacing: number): number =>
  Math.floor(Math.log(price * 1e-12) / Math.log(1.0001) / spacing) * spacing

export interface PresetDef {
  id: string
  label: string
  blurb: string
}
export const PRESETS: PresetDef[] = [
  { id: 'honest', label: 'honest', blurb: 'A range centred on the pool price, no swap.' },
  { id: 'greedy', label: 'greedy range', blurb: 'Centre pushed 0.6% off the price, past the ±0.30% limit on the range centre.' },
  { id: 'pin', label: 'pin the price', blurb: 'A range hugging the price, narrower than the hook allows.' },
  { id: 'deep', label: 'deep swap', blurb: 'A swap that accepts a price 1.5% below the reference, over the 0.30% limit.' },
  { id: 'stale', label: 'stale pool', blurb: 'The tightest tolerance (1 bp). Refuses if the pool has drifted from the makers at all.' },
  { id: 'soon', label: 'too soon', blurb: 'A normal move sent inside the 6-hour cooldown.' },
]

export function buildPreset(id: string, poolPrice: number, spacing: number, nonce: bigint): Intent {
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 600)
  const base: Intent = {
    tickLower: priceToTick(poolPrice * 0.99, spacing),
    tickUpper: priceToTick(poolPrice * 1.01, spacing),
    boundMode: 0,
    maxDeviationBps: 30,
    swapZeroForOne: false,
    swapAmountIn: 0n,
    maxShortfallBps: 30,
    deadline,
    nonce,
  }
  switch (id) {
    case 'greedy': {
      const c = poolPrice * 1.006
      return { ...base, tickLower: priceToTick(c * 0.99, spacing), tickUpper: priceToTick(c * 1.01, spacing) }
    }
    case 'pin':
      return { ...base, tickLower: priceToTick(poolPrice * 0.9995, spacing), tickUpper: priceToTick(poolPrice * 1.0005, spacing) }
    case 'deep':
      return { ...base, swapZeroForOne: true, swapAmountIn: 1_000_000n, maxShortfallBps: 150 }
    case 'stale':
      return { ...base, maxDeviationBps: 1 }
    case 'soon':
      return base
    default:
      return base
  }
}

export interface Verdict {
  kind: 'executed' | 'refused' | 'error'
  title: string
  plain: string
  limit: string
  reasonCode?: number
  errorName?: string
}

const THROWAWAY = '0x1234567890123456789012345678901234567890'

export async function simulateRebalance(intent: Intent, signature: Hex): Promise<Verdict> {
  const data = encodeFunctionData({ abi: hookAbi, functionName: 'rebalance', args: [intent, signature] })
  const res = await rawCall(config.hook, data, 'latest', THROWAWAY)
  if (res.ok) {
    return { kind: 'executed', title: 'The hook would accept it.', plain: 'Simulated against mainnet’s current block, every limit passed. On chain this move would execute.', limit: 'all limits passed' }
  }
  if (res.data) {
    try {
      const d = decodeErrorResult({ abi: hookAbi, data: res.data })
      if (d.errorName === 'RebalanceRefused') {
        const code = Number((d.args as unknown as [bigint])[0])
        const info = reasonInfo(code)
        return { kind: 'refused', title: info.name, plain: info.plain, limit: info.limit, reasonCode: code, errorName: d.errorName }
      }
      const named = NAMED_ERRORS[d.errorName]
      if (named) return { kind: 'refused', title: d.errorName, plain: named.plain, limit: named.limit, errorName: d.errorName }
      return { kind: 'refused', title: d.errorName, plain: 'The hook reverted with ' + d.errorName + '.', limit: 'see the hook’s limits', errorName: d.errorName }
    } catch {
      return { kind: 'error', title: 'Reverted', plain: 'The hook reverted and the reason could not be decoded.', limit: res.data }
    }
  }
  return { kind: 'error', title: 'Simulation failed', plain: res.message || 'The RPC did not return a verdict.', limit: '' }
}

export function encodeTryRebalance(intent: Intent, signature: Hex): Hex {
  return encodeFunctionData({ abi: hookAbi, functionName: 'tryRebalance', args: [intent, signature] })
}
