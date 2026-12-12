import { useEffect, useRef, useState } from "react"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

const METRIC_RE = /^(\D*?)(-?\d(?:[\d., \u00a0\u202f]*\d)?)(\D*)$/
const GROUPED_RE = /^-?\d{1,3}(?:([., \u00a0\u202f])\d{3})(?:\1\d{3})*(?:[.,]\d+)?$/

function parseMetricNumber(token: string) {
  const separators = (token.match(/[.,]/g) ?? []) as string[]
  const last = separators[separators.length - 1]
  let grouping = token.match(GROUPED_RE)?.[1]
  // "1.234" is a decimal; only a repeated dot, or one before a decimal comma, groups thousands.
  if (grouping === "." && separators.length === 1) grouping = undefined
  if (!grouping && separators.length > 1) return null
  const decimal = last && last !== grouping ? last : undefined
  const digits = grouping ? token.split(grouping).join("") : token
  const normalized = decimal ? digits.replace(decimal, ".") : digits
  const n = Number(normalized)
  if (!Number.isFinite(n)) return null
  return { n, decimals: normalized.split(".")[1]?.length ?? 0, grouping, decimal }
}

export function splitMetricText(text: string) {
  const match = text.trim().match(METRIC_RE)
  if (!match) return null
  const parsed = parseMetricNumber(match[2])
  if (!parsed) return null
  return { prefix: match[1], suffix: match[3], ...parsed }
}

type MetricParts = NonNullable<ReturnType<typeof splitMetricText>>

export function formatMetricFrame(n: number, { prefix, suffix, decimals, grouping, decimal }: MetricParts) {
  const [whole, fraction] = n.toFixed(Math.min(3, decimals)).split(".")
  const grouped = grouping ? whole.replace(/\B(?=(\d{3})+$)/g, grouping) : whole
  return `${prefix}${grouped}${fraction ? `${decimal ?? "."}${fraction}` : ""}${suffix}`
}

export function useAnimatedMetricText(text: string, enabled: boolean) {
  const [shown, setShown] = useState(text)
  const fromRef = useRef(splitMetricText(text)?.n ?? 0)

  useEffect(() => {
    const parsed = splitMetricText(text)
    if (!enabled || !parsed) {
      setShown(text)
      if (parsed) fromRef.current = parsed.n
      return
    }
    const from = fromRef.current
    const to = parsed.n
    fromRef.current = to
    if (from === to) {
      setShown(text)
      return
    }
    const started = performance.now()
    const duration = 700
    let frame = 0
    const tick = (now: number) => {
      const t = Math.min(1, (now - started) / duration)
      // Land on the caller's exact text, whatever its number format.
      if (t === 1) {
        setShown(text)
        return
      }
      const eased = 1 - (1 - t) ** 3
      const n = from + (to - from) * eased
      setShown(formatMetricFrame(n, parsed))
      frame = requestAnimationFrame(tick)
    }
    frame = requestAnimationFrame(tick)
    return () => cancelAnimationFrame(frame)
  }, [enabled, text])

  return shown
}

export function MotionNumber({
  value,
  className,
}: {
  value: string
  className?: string
}) {
  const reduce = useAppPreferencesStore((s) => s.reduceAnimations)
  const shown = useAnimatedMetricText(value, !reduce)
  return (
    <span className={className} data-motion-number={splitMetricText(value) ? "1" : undefined}>
      {shown}
    </span>
  )
}
