import { useMemo, useState } from "react"
import { Info } from "lucide-react"
import { PeriodSegments } from "@/components/modern/period-segments"
import { SpendHero } from "@/components/modern/spend-hero"
import { CopyUsageCard } from "@/components/modern/copy-usage-card"
import {
  Tooltip,
  TooltipContent,
  TooltipTrigger,
} from "@/components/ui/tooltip"
import { useSpendFocus } from "@/hooks/app/use-spend-focus"
import { useRetainedSpend } from "@/hooks/app/use-retained-spend"
import { formatMoney } from "@/lib/locale-format"
import type { PluginOutput } from "@/lib/plugin-types"
import { saveShowTotalSpend } from "@/lib/settings"
import { retainedSpendDays, SPEND_PERIOD_SLOTS, type SpendPeriodSlot } from "@/lib/spend-periods"
import {
  TOTAL_SPEND_METRIC_TITLE,
  TOTAL_SPEND_PERIODS,
  RETAINED_SPEND_PERIODS,
  aggregateTotalSpend,
  spendCapableProviders,
  sumAmounts,
  totalSpendRows,
  totalSpendPeriodLabel,
  type TotalSpendPeriod,
  type TotalSpendProvider,
} from "@/lib/total-spend"
import { cn } from "@/lib/utils"
import { spendShareCard } from "@/lib/usage-share-card"
import { providerFamily } from "@/lib/provider-family"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

type TotalSpendCardProps = {
  providers: TotalSpendProvider[]
  outputs: Map<string, PluginOutput | null | undefined> | Record<string, PluginOutput | null | undefined>
  compact?: boolean
  className?: string
  providerName?: (id: string) => string
  nowMs?: number
}

export function TotalSpendCard({ providers, outputs, compact, className, providerName, nowMs }: TotalSpendCardProps) {
  const showTotalSpend = useAppPreferencesStore((s) => s.showTotalSpend)
  const showTurnedOffUsage = useUsagePresentationStore((s) => s.showTurnedOffUsage)
  const spendPeriods = useUsagePresentationStore((s) => s.spendPeriods)
  const hiddenSources = useUsagePresentationStore((s) => s.hiddenHistorySources)
  const showAccountIdentity = useAppPreferencesStore((s) => s.showAccountIdentity)
  const { focus, swapFocus } = useSpendFocus()
  const days = spendPeriods ? Math.max(...SPEND_PERIOD_SLOTS.map(slot => retainedSpendDays(spendPeriods[slot]))) : 30
  const { rows: savedRows, failed: savedFailed } = useRetainedSpend(showTotalSpend, days)

  const [selectedPeriod, setPeriod] = useState<TotalSpendPeriod>("Today")
  const [selectedSlot, setSlot] = useState<SpendPeriodSlot>("first")
  const period = spendPeriods?.[selectedSlot] ?? (selectedPeriod === "7 Days" && savedRows === null ? "Today" : selectedPeriod)
  const day = nowMs === undefined ? undefined : new Date(nowMs).setHours(0, 0, 0, 0)
  const hidden = useMemo(() => new Set(hiddenSources), [hiddenSources])
  const capable = useMemo(() => spendCapableProviders(providers.filter(provider => !hidden.has(provider.id)), outputs),
    [providers, outputs, hidden])
  const dailyRows = useMemo(() => {
    if (!savedRows) return []
    const enabled = new Set(providers.map((provider) => provider.id))
    return savedRows.filter((row) => !hidden.has(row.instanceId) && (showTurnedOffUsage || enabled.has(row.instanceId)))
      .map((row) => !showAccountIdentity && providerName ? { ...row, displayName: providerName(row.instanceId) } : row)
  }, [savedRows, providers, showTurnedOffUsage, showAccountIdentity, providerName, hidden])

  const total = useMemo(
    () => aggregateTotalSpend({
      period, providers: capable, outputs, dailyRows, now: day === undefined ? undefined : new Date(day),
    }),
    [period, capable, outputs, dailyRows, day],
  )
  const rows = useMemo(() => totalSpendRows(total, focus), [total, focus])
  const totals = {
    tokens: sumAmounts(rows.map((row) => row.tokens)),
    cost: sumAmounts(rows.map((row) => row.cost)),
  }
  const exact = [
    totals.cost ? `${totals.cost.lowerBound ? "≥" : ""}${formatMoney(totals.cost.value, { sourceCurrency: "USD" })}` : null,
    totals.tokens ? `${totals.tokens.lowerBound ? "≥" : ""}${Math.round(totals.tokens.value).toLocaleString()} tokens` : null,
    total.slices.some((slice) => slice.estimated) ? "Estimated from local logs" : null,
  ].filter((part) => part != null).join(" · ")

  if (!showTotalSpend || (capable.length === 0 && dailyRows.length === 0 && !savedFailed)) return null

  const names = [...new Set([...capable.map((p) => p.displayName), ...rows.map((row) => row.name)])]
  const info = names.length ? `Only includes ${names.join(", ")}.` : "Includes providers that report local spend or tokens."

  const periodPicker = spendPeriods ? (
    <PeriodSegments options={SPEND_PERIOD_SLOTS} selected={selectedSlot}
      labels={spendPeriods} compact={compact} onSelect={setSlot}
      ariaLabels={{
        first: `First Period: ${spendPeriods.first}`,
        middle: `Middle Period: ${spendPeriods.middle}`,
        last: `Last Period: ${spendPeriods.last}`,
      }} />
  ) : (
    <PeriodSegments options={savedRows ? RETAINED_SPEND_PERIODS : TOTAL_SPEND_PERIODS} selected={period}
      labels={{ "Last 30 Days": "30 Days" }} compact={compact} onSelect={setPeriod} />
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
        {rows.length ? (
          <CopyUsageCard label="Copy Total Spend Screenshot" card={() => spendShareCard({
            title: "Total Spend", period: totalSpendPeriodLabel(period), totals, rows, focus,
            estimated: total.slices.some((slice) => slice.estimated),
            nameFor: (row) => useAppPreferencesStore.getState().showAccountIdentity
              ? row.name : providerName?.(row.id) ?? providerFamily(row.id),
          })} />
        ) : null}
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
      {savedFailed ? <p role="alert" className="px-2 text-[11px] text-muted-foreground">Couldn’t refresh saved spend.</p> : null}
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
