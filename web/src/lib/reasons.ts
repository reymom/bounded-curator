// The hook's Refusal enum, in the order the contract defines it. Index 0 is the
// "none / executed" sentinel returned by tryRebalance when executed === true;
// the refusal reasons follow in the order documented for the hook.
export interface ReasonInfo {
  code: number
  name: string
  plain: string
  limit: string
}

export const REASONS: ReasonInfo[] = [
  { code: 0, name: 'None', plain: 'The hook allowed it.', limit: '' },
  { code: 1, name: 'Expired', plain: 'The intent’s deadline has passed.', limit: 'deadline must be in the future' },
  { code: 2, name: 'InvalidRange', plain: 'The range is malformed — lower must be below upper, on the tick grid.', limit: 'lower < upper, aligned to tick spacing' },
  { code: 3, name: 'RangeTooNarrow', plain: 'The range is narrower than the hook allows.', limit: 'range width ≥ minimum' },
  { code: 4, name: 'RateLimited', plain: 'Too soon since the last rebalance.', limit: '≥ 6 h between rebalances · ≤ 1 per block' },
  { code: 5, name: 'SwapExceedsInventory', plain: 'The swap asks for more than the vault holds idle.', limit: 'swap ≤ idle inventory' },
  { code: 6, name: 'NoReference', plain: 'No market makers’ price exists in this block.', limit: 'a same-block reference is required' },
  { code: 7, name: 'RangeOffReference', plain: 'The range’s centre is too far from the makers’ reference.', limit: 'range centre within ±0.30%' },
  { code: 8, name: 'PoolOffReference', plain: 'The pool’s own price is too far from the makers’ reference.', limit: 'pool price within ±0.05%' },
  { code: 9, name: 'NoSwapQuote', plain: 'No maker quote is available to price the swap.', limit: 'a swap needs a fresh quote' },
  { code: 10, name: 'QuoteOffReference', plain: 'The swap quote is too far from the reference.', limit: 'quote within the deviation band' },
  { code: 11, name: 'SwapBelowFloor', plain: 'The swap accepts a price too far below the reference.', limit: 'swap at most 0.30% below reference' },
  { code: 12, name: 'SwapFailed', plain: 'The swap could not be executed.', limit: 'swap must succeed' },
  { code: 13, name: 'PoolPriceMoved', plain: 'The pool price moved while the intent was being checked.', limit: 'pool price must stay put' },
]

export function reasonInfo(code: number): ReasonInfo {
  return REASONS[code] ?? { code, name: 'Reason ' + code, plain: 'The hook refused this intent (reason code ' + code + ').', limit: 'see the hook’s limits' }
}

// Named errors the hook can revert with, in plain words.
export const NAMED_ERRORS: Record<string, { plain: string; limit: string }> = {
  InvalidSignature: { plain: 'Not signed by the curator’s key.', limit: 'only the curator’s key may sign' },
  InvalidNonce: { plain: 'This intent’s nonce was already used.', limit: 'each nonce is consumed once' },
  NotCurator: { plain: 'The signer is not the curator.', limit: 'only the curator’s key may sign' },
  PoolPriceMoved: { plain: 'The pool price moved while the intent was being checked.', limit: 'pool price must stay put' },
  CuratorNotDue: { plain: 'The curator change is not due yet.', limit: 'curator delay' },
  Reentrancy: { plain: 'Reentrant call refused.', limit: 'no reentrancy' },
}
