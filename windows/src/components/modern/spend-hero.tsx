import { useState, type ReactNode } from "react"
import { ChevronDown, ChevronRight } from "lucide-react"
import { FocusFigures } from "@/components/modern/focus-figures"
import { ShareBar } from "@/components/modern/share-bar"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import { formatSpendAmount, type SpendAmount, type SpendRow } from "@/lib/spend-rows"
import { TOTAL_SPEND_METRIC_TITLE, otherMetric, type TotalSpendMetric } from "@/lib/total-spend"

export const SPEND_UNIT: Record<TotalSpendMetric, string> = { cost: "API cost", tokens: "tokens" }

/**
 * Tokens and API cost together, with one in focus: the two figures (click to swap), the caller's
 * controls, a share bar, and a line per provider with both amounts. Usage History's top card.
 */
export function SpendHero({
  focus,
  totals,
  rows,
  exact,
  compact,
  onSwap,
  children,
}: {
  focus: TotalSpendMetric
  totals: Record<TotalSpendMetric, SpendAmount>
  /** Already in display order. */
  rows: SpendRow[]
  /** Exact amounts for the figures' tooltip. */
  exact: string
  compact?: boolean
  onSwap: () => void
  children?: ReactNode
}) {
  const companion = otherMetric(focus)
  const label = [focus, companion].map((metric) => `${formatSpendAmount(totals[metric], metric)} ${SPEND_UNIT[metric]}`).join(", ")
  return (
    <div className={compact ? "space-y-[10px]" : "space-y-[12px]"}>
      <Tooltip>
        <TooltipTrigger
          render={(props) => (
            <FocusFigures
              {...props}
              figures={[
                { main: formatSpendAmount(totals[focus], focus), unit: SPEND_UNIT[focus] },
                { main: formatSpendAmount(totals[companion], companion), unit: SPEND_UNIT[companion] },
              ]}
              label={`${label}. Swap Focus to ${TOTAL_SPEND_METRIC_TITLE[companion]}`}
              compact={compact}
              onSwap={onSwap}
            />
          )}
        />
        <TooltipContent side="top" className="max-w-[240px] text-xs">
          {exact}
        </TooltipContent>
      </Tooltip>
      {children}
      <ShareBar slices={rows.map((row) => ({ id: row.id, color: row.color, value: row[focus]?.value ?? 0 }))} />
      <SpendLegend rows={rows} focus={focus} />
    </div>
  )
}

/** One line per provider with both amounts; a provider with several accounts opens to list them. */
export function SpendLegend({ rows, focus }: { rows: SpendRow[]; focus: TotalSpendMetric }) {
  return (
    <ul className="space-y-[6px]">
      {rows.map((row) => (
        <LegendRow key={row.id} row={row} focus={focus} />
      ))}
    </ul>
  )
}

function LegendRow({ row, focus }: { row: SpendRow; focus: TotalSpendMetric }) {
  const [expanded, setExpanded] = useState(false)
  if (!row.accounts?.length) {
    return (
      <li>
        <LegendLine row={row} focus={focus} />
      </li>
    )
  }
  const Chevron = expanded ? ChevronDown : ChevronRight
  return (
    <li>
      <button
        type="button"
        aria-expanded={expanded}
        className="block w-full rounded-[4px] text-left outline-none focus-visible:ring-2 focus-visible:ring-ring"
        onClick={() => setExpanded((open) => !open)}
      >
        <LegendLine
          row={row}
          focus={focus}
          mark={<Chevron className="size-3 shrink-0 text-muted-foreground" strokeWidth={2.5} aria-hidden />}
        />
      </button>
      {expanded ? (
        <ul className="mt-[6px] space-y-[6px] pl-4">
          {row.accounts.map((account) => (
            <li key={account.id}>
              <LegendLine row={account} focus={focus} />
            </li>
          ))}
        </ul>
      ) : null}
    </li>
  )
}

function LegendLine({ row, focus, mark }: { row: SpendRow; focus: TotalSpendMetric; mark?: ReactNode }) {
  const companion = otherMetric(focus)
  return (
    <span className="flex items-center gap-2 text-[13px]">
      <span className="size-2 shrink-0 rounded-[2px]" style={{ backgroundColor: row.color }} />
      <span className="flex min-w-0 flex-1 items-center gap-1">
        <span className="truncate" title={row.name}>{row.name}</span>
        {mark}
      </span>
      <span className="shrink-0 font-medium tabular-nums">{formatSpendAmount(row[focus], focus)}</span>
      <span className="w-[60px] shrink-0 text-right text-[12px] tabular-nums text-muted-foreground">
        {formatSpendAmount(row[companion], companion)}
      </span>
    </span>
  )
}
