import { createPublicClient, http, type PublicClient } from 'viem'
import { mainnet } from 'viem/chains'
import { config } from '../config'

export const client: PublicClient = createPublicClient({
  chain: mainnet,
  // Batch JSON-RPC calls into few HTTP requests so the public RPC does not
  // rate-limit the initial burst of reads.
  transport: http(config.rpc, { retryCount: 3, retryDelay: 1000, timeout: 20_000, batch: { wait: 24, batchSize: 12 } }),
  batch: { multicall: false },
})

// viem nests the raw revert payload a few levels down (CallExecutionError ->
// ExecutionRevertedError -> RpcRequestError). Walk the chain and return the
// first non-empty hex `data` so custom errors can be decoded.
export function revertData(err: unknown): `0x${string}` | undefined {
  let cur: unknown = err
  for (let i = 0; i < 8 && cur; i++) {
    const d = (cur as { data?: unknown }).data
    if (typeof d === 'string' && d.startsWith('0x') && d.length > 2) return d as `0x${string}`
    cur = (cur as { cause?: unknown }).cause
  }
  return undefined
}

// Raw eth_call that always surfaces revert data, independent of viem's wrapping.
export async function rawCall(
  to: string,
  data: string,
  block: bigint | 'latest' = 'latest',
  from?: string,
): Promise<{ ok: true; data: `0x${string}` } | { ok: false; data?: `0x${string}`; message: string }> {
  const tag = block === 'latest' ? 'latest' : '0x' + block.toString(16)
  const params: Record<string, string> = { to, data }
  if (from) params.from = from
  const body = JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'eth_call', params: [params, tag] })
  let lastMsg = 'reverted'
  for (let attempt = 0; attempt < 4; attempt++) {
    try {
      const res = await fetch(config.rpc, { method: 'POST', headers: { 'content-type': 'application/json' }, body })
      if (res.status === 403 || res.status === 429 || res.status >= 500) {
        lastMsg = 'rpc http ' + res.status
        await new Promise((r) => setTimeout(r, 700 * (attempt + 1)))
        continue
      }
      const j = await res.json()
      if (j.error) {
        const d = j.error.data
        return { ok: false, data: typeof d === 'string' && d.length > 2 ? (d as `0x${string}`) : undefined, message: j.error.message ?? 'reverted' }
      }
      return { ok: true, data: j.result as `0x${string}` }
    } catch (e) {
      lastMsg = (e as Error).message ?? 'network error'
      await new Promise((r) => setTimeout(r, 700 * (attempt + 1)))
    }
  }
  return { ok: false, message: lastMsg }
}

export async function withRetry<T>(fn: () => Promise<T>, tries = 3, delay = 800): Promise<T> {
  let last: unknown
  for (let i = 0; i < tries; i++) {
    try {
      return await fn()
    } catch (e) {
      last = e
      if (i < tries - 1) await new Promise((r) => setTimeout(r, delay * (i + 1)))
    }
  }
  throw last
}
