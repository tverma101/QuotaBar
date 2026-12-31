import { useMemo, useState } from "react"
import { Info } from "lucide-react"
import { SpendPeriodPicker } from "@/components/modern/spend-period-picker"
import { SpendTrendHero } from "@/components/modern/spend-trend-hero"
import { CopyUsageCard } from "@/components/modern/copy-usage-card"
import {
  Tooltip,
  TooltipContent,
  TooltipTrigger,
} from "@/components/ui/tooltip"
import { useSpendFocus } from "@/hooks/app/use-spend-focus"
import { useRetainedSpend } from "@/hooks/app/use-retained-spend"
import { formatMoney, formatNumberWithDigits } from "@/lib/locale-format"
import type { PluginOutput } from "@/lib/plugin-types"
import { saveShowTotalSpend } from "@/lib/settings"
import { DEFAULT_CUSTOM_SPEND_PERIODS, retainedSpendDays, SPEND_PERIOD_SLOTS, withSpendPeriod, type SpendPeriodSlot } from "@/lib/spend-periods"
import {
  TOTAL_SPEND_METRIC_TITLE,
  aggregateTotalSpend,
  spendCapableProviders,
  sumAmounts,
  totalSpendRows,
  totalSpendPeriodLabel,
  type TotalSpendProvider,
} from "@/lib/total-spend"
import { cn } from "@/lib/utils"
import { spendTrendBars } from "@/lib/spend-trend"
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
  iconFor?: (id: string) => string | undefined
  nowMs?: number
}

export function TotalSpendCard({ providers, outputs, compact, className, providerName, iconFor, nowMs }: TotalSpendCardProps) {
  const showTotalSpend = useAppPreferencesStore((s) => s.showTotalSpend)
  const showTurnedOffUsage = useUsagePresentationStore((s) => s.showTurnedOffUsage)
  const periods = useUsagePresentationStore((s) => s.spendPeriods) ?? DEFAULT_CUSTOM_SPEND_PERIODS
  const updateSpendPeriods = useUsagePresentationStore((s) => s.updateSpendPeriods)
  const showAccountIdentity = useAppPreferencesStore((s) => s.showAccountIdentity)
  const { focus, swapFocus } = useSpendFocus()
  // At least the 30 days the chart draws for a single day.
  const days = Math.max(30, ...SPEND_PERIOD_SLOTS.map(slot => retainedSpendDays(periods[slot])))
  const { rows: savedRows, failed: savedFailed } = useRetainedSpend(showTotalSpend, days)

  const [selectedSlot, setSlot] = useState<SpendPeriodSlot>("first")
  const period = periods[selectedSlot]
  // Providers report these three themselves; any other range is added up from saved days.
  const needsHistory = savedRows === null && !["Today", "Yesterday", "30 Days"].includes(period)
  const day = nowMs === undefined ? undefined : new Date(nowMs).setHours(0, 0, 0, 0)
  const capable = useMemo(() => spendCapableProviders(providers, outputs), [providers, outputs])
  const dailyRows = useMemo(() => {
    if (!savedRows) return []
    const enabled = new Set(providers.map((provider) => provider.id))
    return savedRows.filter((row) => showTurnedOffUsage || enabled.has(row.instanceId))
      .map((row) => !showAccountIdentity && providerName ? { ...row, displayName: providerName(row.instanceId) } : row)
  }, [savedRows, providers, showTurnedOffUsage, showAccountIdentity, providerName])

  const total = useMemo(
    () => aggregateTotalSpend({
      period, providers: capable, outputs, dailyRows, now: day === undefined ? undefined : new Date(day),
    }),
    [period, capable, outputs, dailyRows, day],
  )
  const rows = useMemo(() => totalSpendRows(total, focus), [total, focus])
  const trend = useMemo(
    () => {
      const now = day === undefined ? new Date() : new Date(day)
      return { tokens: spendTrendBars(dailyRows, "tokens", period, now), cost: spendTrendBars(dailyRows, "cost", period, now) }
    },
    [dailyRows, period, day],
  )
  const totals = {
    tokens: sumAmounts(rows.map((row) => row.tokens)),
    cost: sumAmounts(rows.map((row) => row.cost)),
  }
  const exact = [
    totals.cost ? `${totals.cost.lowerBound ? "≥" : ""}${formatMoney(totals.cost.value, { sourceCurrency: "USD" })}` : null,
    totals.tokens ? `${totals.tokens.lowerBound ? "≥" : ""}${formatNumberWithDigits(Math.round(totals.tokens.value), 0)} tokens` : null,
    total.slices.some((slice) => slice.estimated) ? "Estimated from local logs" : null,
  ].filter((part) => part != null).join(" · ")

  if (!showTotalSpend || (capable.length === 0 && dailyRows.length === 0 && !savedFailed)) return null

  const names = [...new Set([...capable.map((p) => p.displayName), ...rows.map((row) => row.name)])]
  const info = names.length ? `Only includes ${names.join(", ")}.` : "Includes providers that report local spend or tokens."

  const periodPicker = (
    <SpendPeriodPicker periods={periods} selected={selectedSlot} compact={compact} onSelect={setSlot}
      onChange={(slot, next) => updateSpendPeriods((saved) => withSpendPeriod(saved ?? DEFAULT_CUSTOM_SPEND_PERIODS, slot, next))} />
  )
  const controls = (
    <div className="flex items-center gap-[6px]">
      <div className="min-w-0 flex-1">{periodPicker}</div>
      <Tooltip>
        <TooltipTrigger
          render={(props) => (
            <span {...props} className="flex cursor-default text-muted-foreground" aria-label="Total Spend info">
              <Info className="size-3.5" strokeWidth={1.75} />
            </span>
          )}
        />
        <TooltipContent side="top" className="max-w-[220px] text-xs">{info}</TooltipContent>
      </Tooltip>
      {rows.length ? (
        <CopyUsageCard label="Copy Total Spend Screenshot" card={() => spendShareCard({
          title: "Total Spend", period: totalSpendPeriodLabel(period), totals, rows, focus,
          estimated: total.slices.some((slice) => slice.estimated),
          nameFor: (row) => useAppPreferencesStore.getState().showAccountIdentity
            ? row.name : providerName?.(row.id) ?? providerFamily(row.id),
        })} />
      ) : null}
    </div>
  )

  return (
    <section className={cn("motion-card space-y-[4px]", className)}>
      <h3 className="sr-only">{TOTAL_SPEND_METRIC_TITLE[focus]}</h3>
      <div className={cn("modern-group-card rounded-[14px] bg-card px-[12px]", compact ? "py-[8px]" : "py-[10px]")}>
        {rows.length === 0 ? (
          <>
            {controls}
            <p className="py-4 text-center text-[13px] text-muted-foreground">
              {needsHistory ? "This period needs saved usage history" : "No usage data for this period"}
            </p>
          </>
        ) : (
          <SpendTrendHero focus={focus} totals={totals} rows={rows} trend={trend} exact={exact} compact={compact}
            iconFor={iconFor} onSwap={swapFocus}>
            {controls}
          </SpendTrendHero>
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
