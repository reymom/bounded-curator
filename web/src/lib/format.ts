export const fmt = (n: number, d = 2): string =>
  Number.isFinite(n) ? n.toLocaleString('en-US', { minimumFractionDigits: d, maximumFractionDigits: d }) : '-'

export const fmtInt = (n: number | bigint): string => Number(n).toLocaleString('en-US')

export function money(v: number, d = 2): string {
  if (!Number.isFinite(v)) return '-'
  const s = v < 0 ? '−' : ''
  return s + '$' + fmt(Math.abs(v), d)
}

export function signedBps(v: number): string {
  if (!Number.isFinite(v)) return '-'
  return (v > 0 ? '+' : '') + fmt(v, 1) + ' bps'
}

export const shortAddr = (a: string): string => (a && a.length > 12 ? a.slice(0, 6) + '…' + a.slice(-4) : a || '-')

export function fmtToken(raw: bigint, decimals: number, d = 6): string {
  const neg = raw < 0n
  const abs = neg ? -raw : raw
  const base = 10n ** BigInt(decimals)
  const whole = abs / base
  const frac = abs % base
  const fracStr = frac.toString().padStart(decimals, '0').slice(0, d)
  return (neg ? '−' : '') + whole.toLocaleString('en-US') + '.' + fracStr
}

export function blockTime(ts: bigint | number): string {
  const d = new Date(Number(ts) * 1000)
  return d.toISOString().slice(11, 16) + ' UTC'
}

export function hoursSince(ts: bigint | number, now: number): number {
  return Math.max(0, (now - Number(ts) * 1000) / 3_600_000)
}

export const EM = '-'
