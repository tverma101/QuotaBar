import { formatShortMoney } from "@/lib/locale-format"
import { parseDollarsFromValue, parseTokensFromValue, type TotalSpendMetric } from "@/lib/total-spend"
import { formatCompactTokens } from "@/lib/usage-history-summary"

/** The two amounts in a provider's "$1.50 · 2.1M tokens" value, keeping its ≥, ≈ or ~ marks. */
export function splitSpendText(value: string): Record<TotalSpendMetric, string | null> {
  const parts = value.split("·").map((part) => part.trim())
  const tokens = parts.find((part) => /\d.*\btokens?$/i.test(part))
  const cost = parts.find((part) => /\$\s*\d/.test(part))
  const mark = (part: string) => /^[≥≈~]+/.exec(part)?.[0] ?? ""
  return {
    tokens: tokens ? `${mark(tokens)}${formatCompactTokens(parseTokensFromValue(tokens))}` : null,
    cost: cost ? `${mark(cost)}${formatShortMoney(parseDollarsFromValue(cost))}` : null,
  }
}
