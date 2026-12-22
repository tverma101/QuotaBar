import { useState, type ReactNode } from "react"
import { ArrowUpDown, ChevronDown, ChevronRight } from "lucide-react"
import { ShareBar } from "@/components/modern/share-bar"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import { formatSpendAmount, type SpendAmount, type SpendRow } from "@/lib/spend-rows"
import { otherMetric, type TotalSpendMetric } from "@/lib/total-spend"
import { cn } from "@/lib/utils"

const UNIT: Record<TotalSpendMetric, string> = { cost: "API cost", tokens: "tokens" }
const TITLE: Record<TotalSpendMetric, string> = { cost: "API Cost", tokens: "Tokens" }

/**
 * Tokens and API cost together, with one in focus: the two figures (click to swap), the caller's
 * controls, a share bar, and a line per provider with both amounts. The dashboard's spend card and
 * Usage History's top card are both this view.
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
  const label = [focus, companion].map((metric) => `${formatSpendAmount(totals[metric], metric)} ${UNIT[metric]}`).join(", ")
  return (
    <div className={compact ? "space-y-[10px]" : "space-y-[12px]"}>
      <Tooltip>
        <TooltipTrigger
          render={(props) => (
            <button
              {...props}
              type="button"
              aria-label={`${label}. Swap Focus to ${TITLE[companion]}`}
              className="flex w-full items-end justify-between gap-2 rounded-[6px] text-left outline-none focus-visible:ring-2 focus-visible:ring-ring"
              onClick={onSwap}
            >
              <span className="min-w-0">
                <Figure amount={totals[focus]} metric={focus} focused compact={compact} />
                <Figure amount={totals[companion]} metric={companion} compact={compact} />
              </span>
              <ArrowUpDown className="mb-[3px] size-3.5 shrink-0 text-muted-foreground" strokeWidth={2} aria-hidden />
            </button>
          )}
        />
        <TooltipContent side="top" className="max-w-[240px] text-xs">
          {exact}
        </TooltipContent>
      </Tooltip>
      {children}
      <ShareBar slices={rows.map((row) => ({ id: row.id, color: row.color, value: row[focus]?.value ?? 0 }))} />
      <ul className="space-y-[6px]">
        {rows.map((row) => (
          <LegendRow key={row.id} row={row} focus={focus} />
        ))}
      </ul>
    </div>
  )
}

function Figure({
  amount,
  metric,
  focused,
  compact,
}: {
  amount: SpendAmount
  metric: TotalSpendMetric
  focused?: boolean
  compact?: boolean
}) {
  return (
    <span
      data-figure={focused ? "focused" : "companion"}
      className={cn("flex items-baseline gap-1.5 truncate leading-tight", !focused && "text-muted-foreground")}
    >
      <span
        className={cn(
          "tabular-nums",
          focused ? cn("font-light tracking-[-0.03em]", compact ? "text-[28px]" : "text-[34px]") : "text-[16px]",
        )}
      >
        {formatSpendAmount(amount, metric)}
      </span>
      <span className={cn("text-muted-foreground", focused ? "text-[13px]" : "text-[12px]")}>{UNIT[metric]}</span>
    </span>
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
