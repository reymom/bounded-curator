import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { createWalletClient, custom, encodeFunctionData, formatUnits, parseAbi, parseUnits, type Hex } from 'viem'
import { mainnet } from 'viem/chains'
import { config, swapConfig, selectedHook, type Address } from '../config'
import { client } from '../lib/rpc'
import { fmt, money, shortAddr } from '../lib/format'
import { bpsOver, quoteAll, rpcRaw, type MakerState, type Quotes } from '../lib/swapQuote'
import { encodeSwapCalldata, poolKeyFor } from '../lib/swapEncode'
import { SectionHead, Reveal } from './ui'

type Eip1193 = { request: (a: { method: string; params?: unknown[] }) => Promise<unknown>; on?: (e: string, f: (...a: unknown[]) => void) => void; removeListener?: (e: string, f: (...a: unknown[]) => void) => void }
const getEth = (): Eip1193 | undefined => (window as unknown as { ethereum?: Eip1193 }).ethereum

const erc20 = parseAbi([
  'function balanceOf(address) view returns (uint256)',
  'function allowance(address,address) view returns (uint256)',
  'function approve(address,uint256) returns (bool)',
])
const permit2Abi = parseAbi([
  'function allowance(address,address,address) view returns (uint160 amount, uint48 expiration, uint48 nonce)',
  'function approve(address token, address spender, uint160 amount, uint48 expiration)',
])

type Dir = 'usdc' | 'weth'
type Token = { symbol: string; address: Address; decimals: number }
const USDC: Token = config.currency0
const WETH: Token = config.currency1

const MAX_UINT256 = 2n ** 256n - 1n
const errText = (e: unknown): string => {
  const m = (e as { shortMessage?: string; message?: string })
  return (m.shortMessage ?? m.message ?? String(e)).split('\n')[0].slice(0, 220)
}

function parseAmount(s: string, decimals: number): bigint | null {
  if (!/^\d*\.?\d*$/.test(s) || s === '' || s === '.') return null
  try { const v = parseUnits(s, decimals); return v > 0n && v < 2n ** 128n ? v : null } catch { return null }
}

type Wallet = { account: Address; chainId: number }
type Funds = { balance: bigint; erc20Allowance: bigint; permitAmount: bigint; permitExpiry: number }
type GasEst = { state: 'none' } | { state: 'busy' } | { state: 'ok'; gas: bigint; withMakers: boolean } | { state: 'fail'; message: string }

export function SwapPage() {
  const hook = useMemo(() => selectedHook(), [])
  const [dir, setDir] = useState<Dir>('usdc')
  const [amountStr, setAmountStr] = useState('1000')
  const [slipStr, setSlipStr] = useState(String(swapConfig.defaultSlippageBps / 100))
  const [quotes, setQuotes] = useState<Quotes | null>(null)
  const [quoteBusy, setQuoteBusy] = useState(false)
  const [quoteErr, setQuoteErr] = useState<string | null>(null)
  const [quotedAt, setQuotedAt] = useState<number | null>(null)
  const [baseFee, setBaseFee] = useState<bigint | null>(null)
  const [wallet, setWallet] = useState<Wallet | null>(null)
  const [funds, setFunds] = useState<Funds | null>(null)
  const [gas, setGas] = useState<GasEst>({ state: 'none' })
  const [txMsg, setTxMsg] = useState<string | null>(null)
  const [txBusy, setTxBusy] = useState(false)

  const zeroForOne = dir === 'usdc'
  const tIn = zeroForOne ? USDC : WETH
  const tOut = zeroForOne ? WETH : USDC
  const amountIn = parseAmount(amountStr, tIn.decimals)
  const hookIsPlaceholder = /^0x0+$/.test(hook)

  // --- quotes, refreshed when the chain head moves -------------------------------------------------
  const reqId = useRef(0)
  const lastHead = useRef<bigint>(0n)
  const runQuote = useCallback(async () => {
    if (amountIn === null) return
    const id = ++reqId.current
    setQuoteBusy(true)
    try {
      const [q, blk] = await Promise.all([
        quoteAll({ hook, zeroForOne, amountIn }),
        rpcRaw(config.rpc, 'eth_getBlockByNumber', ['latest', false]),
      ])
      if (id !== reqId.current) return
      lastHead.current = q.head
      setQuotes(q)
      setQuoteErr(null)
      setQuotedAt(Date.now())
      const bf = (blk.result as { baseFeePerGas?: string } | null)?.baseFeePerGas
      if (bf) setBaseFee(BigInt(bf))
    } catch (e) {
      if (id === reqId.current) setQuoteErr(errText(e))
    } finally {
      if (id === reqId.current) setQuoteBusy(false)
    }
  }, [hook, zeroForOne, amountIn])

  useEffect(() => {
    setQuotes(null)
    if (amountIn === null) return
    const t = setTimeout(runQuote, 350)
    return () => clearTimeout(t)
  }, [runQuote, amountIn])

  useEffect(() => {
    const iv = setInterval(async () => {
      const r = await rpcRaw(config.rpc, 'eth_blockNumber', [])
      const h = BigInt(String(r.result ?? '0x0'))
      if (h > lastHead.current) runQuote()
    }, 4000)
    return () => clearInterval(iv)
  }, [runQuote])

  // --- wallet ---------------------------------------------------------------------------------------
  useEffect(() => {
    const eth = getEth()
    if (!eth) return
    const read = async () => {
      try {
        const accts = (await eth.request({ method: 'eth_accounts' })) as string[]
        const cid = Number(await eth.request({ method: 'eth_chainId' }))
        setWallet(accts[0] ? { account: accts[0] as Address, chainId: cid } : null)
      } catch { /* wallet unavailable */ }
    }
    read()
    eth.on?.('accountsChanged', read)
    eth.on?.('chainChanged', read)
    return () => { eth.removeListener?.('accountsChanged', read); eth.removeListener?.('chainChanged', read) }
  }, [])

  const connect = async () => {
    const eth = getEth()
    if (!eth) return
    try {
      const accts = (await eth.request({ method: 'eth_requestAccounts' })) as string[]
      const cid = Number(await eth.request({ method: 'eth_chainId' }))
      setWallet(accts[0] ? { account: accts[0] as Address, chainId: cid } : null)
    } catch (e) { setTxMsg(errText(e)) }
  }
  const switchChain = async () => {
    try { await getEth()?.request({ method: 'wallet_switchEthereumChain', params: [{ chainId: '0x1' }] }) } catch (e) { setTxMsg(errText(e)) }
  }

  const onMainnet = wallet?.chainId === 1
  const readFunds = useCallback(async () => {
    if (!wallet || !onMainnet) { setFunds(null); return }
    try {
      const [balance, erc20Allowance, p] = await Promise.all([
        client.readContract({ address: tIn.address, abi: erc20, functionName: 'balanceOf', args: [wallet.account] }),
        client.readContract({ address: tIn.address, abi: erc20, functionName: 'allowance', args: [wallet.account, swapConfig.permit2] }),
        client.readContract({ address: swapConfig.permit2, abi: permit2Abi, functionName: 'allowance', args: [wallet.account, tIn.address, swapConfig.universalRouter] }),
      ])
      setFunds({ balance, erc20Allowance, permitAmount: p[0], permitExpiry: Number(p[1]) })
    } catch { setFunds(null) }
  }, [wallet, onMainnet, tIn.address])
  useEffect(() => { readFunds() }, [readFunds, quotedAt])

  // --- derived numbers -------------------------------------------------------------------------------
  const bestV3 = useMemo(() => {
    if (!quotes) return null
    const a = quotes.v3.out, b = quotes.v3Low.out
    if (a === null && b === null) return null
    return a !== null && (b === null || a >= b) ? a : b
  }, [quotes])

  // ETH in USD, from the best v3 quote itself.
  const ethUsd = useMemo(() => {
    if (!quotes || bestV3 === null || amountIn === null || bestV3 === 0n) return null
    return zeroForOne
      ? Number(formatUnits(amountIn, 6)) / Number(formatUnits(bestV3, 18))
      : Number(formatUnits(bestV3, 6)) / Number(formatUnits(amountIn, 18))
  }, [quotes, bestV3, amountIn, zeroForOne])

  const usdOfOut = (raw: bigint): number | null => (zeroForOne ? (ethUsd === null ? null : Number(formatUnits(raw, 18)) * ethUsd) : Number(formatUnits(raw, 6)))
  const slipBps = Math.max(0, Math.min(5000, Math.round(Number(slipStr) * 100) || 0))
  const minOut = bestV3 === null ? null : (bestV3 * BigInt(10_000 - slipBps)) / 10_000n

  const fresh = quotes?.fresh.out ?? null
  const plain = quotes?.plain.out ?? null
  const gainUsd = fresh !== null && bestV3 !== null ? usdOfOut(fresh - bestV3) : null
  const gasUsd = gas.state === 'ok' && baseFee !== null && ethUsd !== null ? (Number(gas.gas * baseFee) / 1e18) * ethUsd : null
  const netUsd = gainUsd !== null && gasUsd !== null ? gainUsd - gasUsd : null

  // --- allowances / readiness --------------------------------------------------------------------------
  const need20 = funds !== null && amountIn !== null && funds.erc20Allowance < amountIn
  const needPermit = funds !== null && amountIn !== null && (funds.permitAmount < amountIn || funds.permitExpiry < Math.floor(Date.now() / 1000) + 120)
  const enoughBalance = funds !== null && amountIn !== null && funds.balance >= amountIn

  const key = useMemo(() => poolKeyFor(hook), [hook])
  const buildCalldata = useCallback((): Hex | null => {
    if (amountIn === null || minOut === null) return null
    return encodeSwapCalldata(key, zeroForOne, amountIn, minOut, BigInt(Math.floor(Date.now() / 1000) + 1200))
  }, [amountIn, minOut, key, zeroForOne])

  // Gas: estimate the real calldata, from the connected account, once approvals and balance are in place.
  const stateForGas = useRef<MakerState | null>(null)
  stateForGas.current = quotes?.state ?? null
  useEffect(() => {
    let cancelled = false
    if (!wallet || !onMainnet || !funds || need20 || needPermit || !enoughBalance || minOut === null) { setGas((g) => (g.state === 'none' ? g : { state: 'none' })); return }
    const data = buildCalldata()
    if (!data) { setGas((g) => (g.state === 'none' ? g : { state: 'none' })); return }
    setGas({ state: 'busy' })
    ;(async () => {
      const tx = { from: wallet.account, to: swapConfig.universalRouter, data }
      let r = await rpcRaw(config.rpc, 'eth_estimateGas', [tx, 'latest'])
      let withMakers = false
      const st = stateForGas.current
      if (r.error && st) {
        const blk = { number: '0x' + st.target.toString(16), time: '0x' + (swapConfig.genesis + swapConfig.slotSeconds * st.slot).toString(16) }
        const r2 = await rpcRaw(config.rpc, 'eth_estimateGas', [tx, '0x' + (st.target - 1n).toString(16), st.overrides, blk])
        if (!r2.error) { r = r2; withMakers = true }
      }
      if (cancelled) return
      if (r.error || typeof r.result !== 'string') setGas({ state: 'fail', message: r.error?.message ?? 'no result' })
      else setGas({ state: 'ok', gas: BigInt(r.result), withMakers })
    })()
    return () => { cancelled = true }
  }, [wallet, onMainnet, funds, need20, needPermit, enoughBalance, minOut, buildCalldata, quotedAt])

  // --- transactions -------------------------------------------------------------------------------------
  const send = async (label: string, to: Address, data: Hex, gasLimit?: bigint) => {
    const eth = getEth()
    if (!eth || !wallet) return
    setTxBusy(true)
    setTxMsg(label + ': confirm in your wallet.')
    try {
      const wc = createWalletClient({ chain: mainnet, transport: custom(eth) })
      const hash = await wc.sendTransaction({ account: wallet.account, to, data, gas: gasLimit })
      setTxMsg(label + ': sent, waiting for the block. ' + hash)
      const rc = await client.waitForTransactionReceipt({ hash })
      setTxMsg(label + (rc.status === 'success' ? ': confirmed. ' : ': reverted on chain. ') + hash)
      await readFunds()
    } catch (e) {
      setTxMsg(label + ' not sent: ' + errText(e))
    } finally {
      setTxBusy(false)
    }
  }
  const approveToken = () => send('Approve ' + tIn.symbol + ' for Permit2', tIn.address, encodeFunctionData({ abi: erc20, functionName: 'approve', args: [swapConfig.permit2, MAX_UINT256] }))
  const approvePermit = () => {
    if (amountIn === null) return
    send('Approve the Universal Router in Permit2', swapConfig.permit2,
      encodeFunctionData({ abi: permit2Abi, functionName: 'approve', args: [tIn.address, swapConfig.universalRouter, amountIn, Math.floor(Date.now() / 1000) + 1800] }))
  }
  const doSwap = () => {
    const data = buildCalldata()
    if (!data || gas.state !== 'ok') return
    send('Swap', swapConfig.universalRouter, data, (gas.gas * 12n) / 10n)
  }

  // --- render --------------------------------------------------------------------------------------------
  const fmtOut = (raw: bigint | null) => (raw === null ? '—' : fmt(Number(formatUnits(raw, tOut.decimals)), tOut.decimals === 6 ? 4 : 6) + ' ' + tOut.symbol)
  const bpsVs = (raw: bigint | null) => (raw !== null && bestV3 !== null && bestV3 !== 0n ? bpsOver(raw, bestV3) : null)
  const plainFailed = quotes !== null && plain === null
  const wideNote = (e?: string) => (e ? e.replace(/^execution reverted:?\s*/i, '').slice(0, 140) : '')

  const quoteRows: Array<{ name: string; sub?: string; out: bigint | null; err?: string; vs?: boolean; note?: string }> = quotes
    ? [
        { name: 'Uniswap v3 0.05%', out: quotes.v3.out, err: quotes.v3.error },
        { name: 'Uniswap v3 0.01%', out: quotes.v3Low.out, err: quotes.v3Low.error },
        { name: 'This pool, plain simulation', sub: 'what a normal wallet sees', out: plain, err: quotes.plain.error, vs: true,
          note: plainFailed ? 'This pool cannot be quoted without the makers’ state.' : undefined },
        { name: 'This pool, with the makers’ state for the next block', sub: quotes.makers.length ? quotes.makers.length + ' makers, block ' + String(quotes.target) : undefined, out: fresh, err: quotes.fresh.error, vs: true },
      ]
    : []

  return (
    <section className="mt-6">
      <Reveal>
        <SectionHead num="07" eyebrow="Swap" title="Quote and send a swap through the pool" />
        <p className="mut mt-3 max-w-3xl text-[13.5px]">
          The makers keep their prices current with updates that only land when the block builder places them in front of a swap. In blocks built by
          Titan, Quasar or BuilderNet that happens, and when the makers’ price beats Uniswap v3 the swap receives it less 1 bp. In any other block
          there are no fresh updates and the swap receives Uniswap v3’s price. A plain simulation never includes the updates, so a wallet cannot show
          the maker price; the fourth line below adds Titan’s state for the next block to the simulation.
        </p>
      </Reveal>

      <div className="grid gap-5 mt-5 lg:grid-cols-[minmax(0,420px)_minmax(0,1fr)] items-start">
        <div className="card panelpad">
          <div className="flex gap-2 mb-4" role="group" aria-label="Direction">
            <button className={'preset ' + (dir === 'usdc' ? 'on' : '')} onClick={() => setDir('usdc')} aria-pressed={dir === 'usdc'}>USDC → WETH</button>
            <button className={'preset ' + (dir === 'weth' ? 'on' : '')} onClick={() => setDir('weth')} aria-pressed={dir === 'weth'}>WETH → USDC</button>
          </div>
          <label className="label block mb-1.5" htmlFor="swap-amount">You pay ({tIn.symbol})</label>
          <input id="swap-amount" type="number" inputMode="decimal" min="0" step="any" value={amountStr} onChange={(e) => setAmountStr(e.target.value)} />
          {amountIn === null && <div className="note c-amber mt-1.5">Enter an amount above zero.</div>}
          <div className="note mt-1.5">ETH is not supported, WETH only. {zeroForOne ? 'Pool order: USDC is currency0.' : 'Pool order: WETH is currency1.'}</div>

          <label className="label block mt-4 mb-1.5" htmlFor="swap-slip">Slippage against the best v3 quote (%)</label>
          <input id="swap-slip" type="number" inputMode="decimal" min="0" max="50" step="0.1" value={slipStr} onChange={(e) => setSlipStr(e.target.value)} />
          <div className="note mt-1.5">Minimum received: {minOut === null ? '—' : fmtOut(minOut)}</div>

          <div className="subcard p-3 mt-4 text-[12px] mut">
            <div className="flex justify-between gap-3"><span>Hook</span><a className="addr" href={config.etherscan + '/address/' + hook} target="_blank" rel="noreferrer">{shortAddr(hook)}</a></div>
            <div className="flex justify-between gap-3"><span>Pool</span><span className="mono">USDC / WETH, fee 0.05%, spacing 10</span></div>
            {hookIsPlaceholder && <div className="c-amber mt-1">No hook address is set.</div>}
          </div>

          <div className="mt-5 grid gap-2">
            {!getEth() && <div className="note c-amber">No browser wallet found. Quotes work without one.</div>}
            {getEth() && !wallet && <button className="btn btn-hot" onClick={connect}>Connect wallet</button>}
            {wallet && !onMainnet && <button className="btn btn-hot" onClick={switchChain}>Switch wallet to Ethereum mainnet</button>}
            {wallet && onMainnet && (
              <>
                <div className="note">
                  {shortAddr(wallet.account)} · {tIn.symbol} balance {funds ? fmt(Number(formatUnits(funds.balance, tIn.decimals)), tIn.decimals === 6 ? 2 : 6) : '…'}
                  {funds && <> · Permit2 allowance {funds.erc20Allowance > 2n ** 200n ? 'unlimited' : fmt(Number(formatUnits(funds.erc20Allowance, tIn.decimals)), 2)}</>}
                </div>
                {funds && amountIn !== null && !enoughBalance && <div className="note c-red">Balance is below the amount.</div>}
                {need20 && <button className="btn btn-hot" disabled={txBusy || amountIn === null} onClick={approveToken}>1. Approve {tIn.symbol} for Permit2</button>}
                {!need20 && needPermit && <button className="btn btn-hot" disabled={txBusy || amountIn === null} onClick={approvePermit}>{funds ? '2. ' : ''}Approve the Universal Router in Permit2 (this amount, 30 min)</button>}
                {!need20 && !needPermit && (
                  <button className="btn btn-hot" disabled={txBusy || gas.state !== 'ok' || !enoughBalance || minOut === null} onClick={doSwap}>
                    {gas.state === 'busy' ? 'Estimating gas…' : 'Swap ' + (amountIn === null ? '' : amountStr) + ' ' + tIn.symbol}
                  </button>
                )}
              </>
            )}
            {gas.state === 'fail' && (
              <div className="note c-red">
                The gas estimate failed ({wideNote(gas.message)}), so the swap is not offered. This usually means the swap would revert in the current
                block, for example because the makers’ updates are not in front of it.
              </div>
            )}
            {txMsg && <div className="note break-all">{txMsg}</div>}
          </div>
        </div>

        <div className="card panelpad min-w-0">
          <div className="flex items-center justify-between gap-3 flex-wrap mb-3">
            <span className="label">Quotes for {amountIn === null ? '—' : amountStr + ' ' + tIn.symbol}</span>
            <span className="label">{quoteBusy ? <span className="c-amber">refreshing…</span> : quotes ? <>block {String(quotes.head)}{quotes.target ? ' · next ' + String(quotes.target) : ''}</> : null}</span>
          </div>
          {quoteErr && <div className="note c-red mb-2">Quote failed: {quoteErr}</div>}
          {!quotes && !quoteErr && amountIn !== null && <div className="mut text-[12.5px]">Loading quotes…</div>}
          <div className="grid gap-2">
            {quoteRows.map((r) => {
              const bps = r.vs ? bpsVs(r.out) : null
              const usd = r.vs && r.out !== null && bestV3 !== null ? usdOfOut(r.out - bestV3) : null
              return (
                <div key={r.name} className="subcard p-3">
                  <div className="flex justify-between gap-3 flex-wrap">
                    <div className="min-w-0">
                      <div className="text-[13px]">{r.name}</div>
                      {r.sub && <div className="note">{r.sub}</div>}
                    </div>
                    <div className="text-right">
                      <div className="mono text-[14px]">{fmtOut(r.out)}</div>
                      {bps !== null && <div className={'note ' + (bps >= 0 ? 'c-lime' : 'c-red')}>{(bps >= 0 ? '+' : '') + fmt(bps, 1)} bps{usd !== null ? ' · ' + (usd >= 0 ? '+' : '') + money(usd) : ''} vs best v3</div>}
                    </div>
                  </div>
                  {r.out === null && (r.note || r.err) && <div className="note c-amber mt-1">{r.note ?? wideNote(r.err)}</div>}
                </div>
              )
            })}
          </div>

          {quotes && (
            <div className="mt-4 grid gap-1">
              <div className="limit"><span>Makers’ state from Titan</span><b>{quotes.state ? quotes.makers.join(', ') : 'unavailable'}</b></div>
              {quotes.makersError && <div className="note c-amber">{wideNote(quotes.makersError)}</div>}
              <div className="limit"><span>Difference against the best v3</span><b>{fresh !== null && bestV3 !== null ? (bpsVs(fresh)! >= 0 ? '+' : '') + fmt(bpsVs(fresh)!, 1) + ' bps' + (gainUsd !== null ? ' · ' + (gainUsd >= 0 ? '+' : '') + money(gainUsd) : '') : '—'}</b></div>
              <div className="limit">
                <span>Gas estimate</span>
                <b>
                  {gas.state === 'ok' ? fmt(Number(gas.gas), 0) + ' gas' + (gas.withMakers ? ' (with the makers’ state)' : '') : gas.state === 'busy' ? 'estimating…' : gas.state === 'fail' ? 'estimate failed' : 'connect a wallet and approve to estimate'}
                </b>
              </div>
              <div className="limit"><span>Gas cost at the current base fee{baseFee !== null ? ' (' + fmt(Number(baseFee) / 1e9, 3) + ' gwei)' : ''}</span><b>{gasUsd !== null ? money(gasUsd) : '—'}</b></div>
              <div className="limit"><span>Net of gas, against the best v3 quote</span><b className={netUsd !== null ? (netUsd >= 0 ? 'c-lime' : 'c-red') : ''}>{netUsd !== null ? (netUsd >= 0 ? '+' : '') + money(netUsd) : '—'}</b></div>
              <div className="note mt-1">
                The net subtracts only this swap’s gas; a v3 swap has its own gas, which is not counted. The maker price exists only in blocks where the
                updates land; in other blocks the output is the v3 price. The minimum received is set from the best v3 quote.
              </div>
            </div>
          )}
        </div>
      </div>
    </section>
  )
}
