import { useEffect, useRef, useState } from "react"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

const METRIC_RE = /^(\D*?)(-?\d[\d.,' \u00a0\u202f]*\d|-?\d+)(\D*)$/
const GROUPED_COMMA_RE = /^-?\d{1,3}(,\d{3})+(\.\d+)?$/
const GROUPED_DOT_RE = /^-?\d{1,3}(\.\d{3}){2,}$/
const GROUPED_SPACE_RE = /^-?\d{1,3}([ \u00a0\u202f]\d{3})+$/

type ParsedMetricNumber = { n: number; decimals: number; grouping?: string }

function parseMetricNumber(token: string): ParsedMetricNumber | null {
  const sign = token.startsWith("-") ? -1 : 1
  const body = sign < 0 ? token.slice(1) : token
  const noSpaces = body.replace(/[ \u00a0\u202f]/g, "")
  const hasSpaceGrouping = GROUPED_SPACE_RE.test(token.replace(/\u00a0/g, " ").replace(/\u202f/g, " "))
  const compact = noSpaces.replace(/'/g, "")

  let normalized: string
  let grouping: string | undefined
  let decimals = 0

  const hasDot = compact.includes(".")
  const hasComma = compact.includes(",")
  if (hasDot && hasComma) {
    const decimalSep = compact.lastIndexOf(",") > compact.lastIndexOf(".") ? "," : "."
    grouping = decimalSep === "," ? "." : ","
    const withoutGrouping = compact.split(grouping).join("")
    normalized = decimalSep === "," ? withoutGrouping.replace(",", ".") : withoutGrouping
  } else if (hasComma) {
    if (GROUPED_COMMA_RE.test(compact)) {
      grouping = ","
      normalized = compact.replace(/,/g, "")
    } else {
      normalized = compact.replace(",", ".")
    }
  } else if (hasDot && GROUPED_DOT_RE.test(compact)) {
    grouping = "."
    normalized = compact.replace(/\./g, "")
  } else if (hasSpaceGrouping && /^\d+$/.test(compact)) {
    grouping = " "
    normalized = compact
  } else {
    normalized = compact
  }

  const n = Number(normalized)
  if (!Number.isFinite(n)) return null
  if (normalized.includes(".")) {
    decimals = normalized.split(".")[1]?.length ?? 0
  }
  return { n: sign * n, decimals, grouping }
}

export function splitMetricText(text: string) {
  const match = text.trim().match(METRIC_RE)
  if (!match) return null
  const parsed = parseMetricNumber(match[2])
  if (!parsed) return null
  return { prefix: match[1], n: parsed.n, decimals: parsed.decimals, suffix: match[3], grouping: parsed.grouping }
}

function formatPart(n: number, decimals: number, grouping?: string) {
  const fixed = decimals > 0 ? n.toFixed(Math.min(3, decimals)) : String(Math.round(n))
  if (!grouping) return fixed
  const negative = fixed.startsWith("-")
  const unsigned = negative ? fixed.slice(1) : fixed
  const [intPart, fracPart] = unsigned.split(".")
  const grouped = intPart.replace(/\B(?=(\d{3})+(?!\d))/g, grouping)
  return `${negative ? "-" : ""}${grouped}${fracPart ? `.${fracPart}` : ""}`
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
      const eased = 1 - (1 - t) ** 3
      const n = from + (to - from) * eased
      setShown(`${parsed.prefix}${formatPart(n, parsed.decimals, parsed.grouping)}${parsed.suffix}`)
      if (t < 1) frame = requestAnimationFrame(tick)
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
