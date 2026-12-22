import { useMemo, useState } from "react"
import { Info } from "lucide-react"
import { SpendHero } from "@/components/modern/spend-hero"
import {
  Tooltip,
  TooltipContent,
  TooltipTrigger,
} from "@/components/ui/tooltip"
import { useSpendFocus } from "@/hooks/app/use-spend-focus"
import { formatMoney } from "@/lib/locale-format"
import type { PluginOutput } from "@/lib/plugin-types"
import { saveShowTotalSpend } from "@/lib/settings"
import {
  TOTAL_SPEND_METRIC_TITLE,
  TOTAL_SPEND_PERIOD_SHORT,
  TOTAL_SPEND_PERIODS,
  aggregateTotalSpend,
  spendCapableProviders,
  sumAmounts,
  totalSpendRows,
  type TotalSpendPeriod,
  type TotalSpendProvider,
} from "@/lib/total-spend"
import { cn } from "@/lib/utils"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

type TotalSpendCardProps = {
  providers: TotalSpendProvider[]
  outputs: Map<string, PluginOutput | null | undefined> | Record<string, PluginOutput | null | undefined>
  compact?: boolean
  className?: string
}

export function TotalSpendCard({ providers, outputs, compact, className }: TotalSpendCardProps) {
  const showTotalSpend = useAppPreferencesStore((s) => s.showTotalSpend)
  const { focus, swapFocus } = useSpendFocus()

  const [period, setPeriod] = useState<TotalSpendPeriod>("Today")
  const capable = useMemo(
    () => spendCapableProviders(providers, outputs),
    [providers, outputs],
  )

  const total = useMemo(
    () => aggregateTotalSpend({ period, providers: capable, outputs }),
    [period, capable, outputs],
  )
  const rows = useMemo(() => totalSpendRows(total, focus), [total, focus])
  const totals = {
    tokens: sumAmounts(rows.map((row) => row.tokens)),
    cost: sumAmounts(rows.map((row) => row.cost)),
  }
  const exact = [
    totals.cost ? formatMoney(totals.cost.value, { sourceCurrency: "USD" }) : null,
    totals.tokens ? `${Math.round(totals.tokens.value).toLocaleString()} tokens` : null,
    total.slices.some((slice) => slice.estimated) ? "Estimated from local logs" : null,
  ].filter((part) => part != null).join(" · ")

  if (!showTotalSpend || capable.length === 0) return null

  const info = `Only includes ${capable.map((p) => p.displayName).join(", ")}.`

  const periodPicker = (
    <div className="flex rounded-full bg-segment p-[3px]">
      {TOTAL_SPEND_PERIODS.map((candidate) => {
        const selected = candidate === period
        return (
          <button
            key={candidate}
            type="button"
            aria-pressed={selected}
            className={cn(
              "flex-1 rounded-full px-2 text-[13px] transition-colors",
              compact ? "py-[3px]" : "py-[5px]",
              selected
                ? "bg-segment-selected font-semibold text-foreground ring-1 ring-hairline shadow-[0_1px_3px_rgba(0,0,0,0.18)]"
                : "font-medium text-muted-foreground hover:text-foreground",
            )}
            onClick={() => setPeriod(candidate)}
          >
            {TOTAL_SPEND_PERIOD_SHORT[candidate]}
          </button>
        )
      })}
    </div>
  )

  return (
    <section className={cn("motion-card", compact ? "space-y-[2px]" : "space-y-[4px]", className)}>
      <header className="flex items-center gap-1.5 px-[8px]">
        <h3 className={cn("font-semibold tracking-[-0.01em]", compact ? "text-[15px]" : "text-[17px]")}>
          {TOTAL_SPEND_METRIC_TITLE[focus]}
        </h3>
        <Tooltip>
          <TooltipTrigger
            render={(props) => (
              <span
                {...props}
                className="flex cursor-default text-muted-foreground"
                aria-label="Total Spend info"
              >
                <Info className="size-4" strokeWidth={1.75} />
              </span>
            )}
          />
          <TooltipContent side="top" className="max-w-[220px] text-xs">
            {info}
          </TooltipContent>
        </Tooltip>
      </header>

      <div className={cn("modern-group-card rounded-[14px] bg-card px-[14px]", compact ? "py-[10px]" : "py-[12px]")}>
        {rows.length === 0 ? (
          <>
            {periodPicker}
            <p className="py-6 text-center text-[13px] text-muted-foreground">No usage data for this period</p>
          </>
        ) : (
          <SpendHero focus={focus} totals={totals} rows={rows} exact={exact} compact={compact} onSwap={swapFocus}>
            {periodPicker}
          </SpendHero>
        )}
      </div>
    </section>
  )
}

/** Settings / Customize toggle helper — persists showTotalSpend. */
export function useTotalSpendVisibilityToggle() {
  const showTotalSpend = useAppPreferencesStore((s) => s.showTotalSpend)
  const setShowTotalSpend = useAppPreferencesStore((s) => s.setShowTotalSpend)
  return {
    showTotalSpend,
    setShowTotalSpend: (checked: boolean) => {
      setShowTotalSpend(checked)
      void saveShowTotalSpend(checked).catch((e) => console.error("saveShowTotalSpend:", e))
    },
  }
}
