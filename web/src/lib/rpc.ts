import { createPublicClient, fallback, http, type PublicClient } from 'viem'
import { mainnet } from 'viem/chains'
import { rpcList } from '../config'

// Several public RPCs behind one transport: a node that is down, rate-limited or refusing the origin is skipped.
const transports = rpcList().map((u) => http(u, { retryCount: 0, timeout: 9_000, batch: { wait: 20, batchSize: 16 } }))

export const client: PublicClient = createPublicClient({
  chain: mainnet,
  transport: fallback(transports, { retryCount: 1, retryDelay: 400 }),
  batch: { multicall: false },
})

export type RawResult = { result?: unknown; error?: { message?: string; data?: unknown } }

// A JSON-RPC call through the fallback transport. Never throws: a failure comes back as `error`, and the
// message is for the console only.
export async function rpcRaw(method: string, params: unknown[]): Promise<RawResult> {
  try {
    const result = await client.request({ method, params } as never)
    return { result }
  } catch (e) {
    const err = e as { message?: string; details?: string; data?: unknown; cause?: { data?: unknown } }
    console.debug('rpc', method, err.details ?? err.message)
    return { error: { message: err.details ?? err.message ?? 'rpc error', data: err.data ?? err.cause?.data } }
  }
}
