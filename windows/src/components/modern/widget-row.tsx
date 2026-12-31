import type { ReactNode } from "react"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import { RateLimitResetsValue } from "@/components/rate-limit-resets-popover"
import { SpendBreakdown } from "@/components/modern/spend-breakdown"
import { UsageSparkline } from "@/components/usage-sparkline"
import type { WidgetData } from "@/lib/widget-data"
import { displayMetricLabel } from "@/lib/metric-display"
import { cn } from "@/lib/utils"

const EXPIRY_DOT: Record<string, string> = {
  normal: "bg-meter-normal",
  warning: "bg-meter-warning",
  critical: "bg-meter-critical",
}

const SPEND_LABELS = new Set(["today", "yesterday", "last 30 days"])

type WidgetRowProps = {
  data: WidgetData
  compact?: boolean
  className?: string
  onRefreshPlugin?: (pluginId: string) => void
  /** A text row directly under another text row pulls up so spend rows read as one cluster. */
  condensedTop?: boolean
}

function TextValue({ data, compact, onRefreshPlugin }: WidgetRowProps) {
  const isResets = data.label === "Rate Limit Resets"
  const showBreakdown =
    Boolean(data.modelBreakdown?.length) &&
    SPEND_LABELS.has(data.label.trim().toLowerCase())

  let valueNode: ReactNode = (
    <span
      className={cn(
        "tabular-nums truncate text-foreground",
        data.loading && "text-muted-foreground animate-pulse",
      )}
    >
      {data.textValue}
    </span>
  )

  if (isResets) {
    valueNode = (
      <RateLimitResetsValue
        countLabel={data.textValue ?? "0 available"}
        expiries={data.resetCreditExpiries ?? []}
        pluginId={data.pluginId}
        compact={compact}
        onClaimed={() => {
          if (data.pluginId) onRefreshPlugin?.(data.pluginId)
        }}
      />
    )
  } else if (showBreakdown && data.modelBreakdown) {
    valueNode = (
      <SpendBreakdown rows={data.modelBreakdown} className="tabular-nums truncate">{data.textValue}</SpendBreakdown>
    )
  }

  if (!data.statusDot || isResets) return valueNode

  const dot = (
    <span
      className={cn("inline-block h-1.5 w-1.5 shrink-0 rounded-full", EXPIRY_DOT[data.statusDot])}
      aria-hidden
    />
  )

  if (data.expiryTooltip) {
    return (
      <Tooltip>
        <TooltipTrigger
          render={(props) => (
            <span {...props} className={cn("flex items-center gap-1", props.className)}>
              {dot}
              {valueNode}
            </span>
          )}
        />
        <TooltipContent side="left" className="max-w-xs whitespace-pre-line text-xs">
          {data.expiryTooltip}
        </TooltipContent>
      </Tooltip>
    )
  }

  return (
    <span className="flex items-center gap-1">
      {dot}
      {valueNode}
    </span>
  )
}

/** One text or chart row of a provider card. Limits are drawn by LimitTiles. */
export function WidgetRow({
  data,
  compact,
  className,
  onRefreshPlugin,
  condensedTop,
}: WidgetRowProps) {
  const label = displayMetricLabel(data.label)
  const labelClass = cn("min-w-0 truncate font-semibold", compact ? "text-[12px]" : "text-[13px]")
  const supportClass = compact ? "text-[11px]" : "text-[12px]"

  if (data.kind === "barChart" && data.barChartPoints?.length) {
    return (
      <div className={cn("px-[12px]", compact ? "py-[4px]" : "py-[6px]", className)}>
        <UsageSparkline
          label={label}
          points={data.barChartPoints}
          note={data.barChartNote}
          variant="mac"
          compact={compact}
        />
      </div>
    )
  }

  const noData = data.loading || data.kind === "barChart"
  return (
    <div
      className={cn(
        "flex items-center justify-between gap-3 px-[12px]",
        condensedTop
          ? compact ? "pt-[1px] pb-[4px]" : "pt-[2px] pb-[6px]"
          : compact ? "py-[4px]" : "py-[6px]",
        className,
      )}
      data-metric-row="text"
    >
      <span className={labelClass} title={label}>{label}</span>
      <div className={cn("flex min-w-0 flex-col items-end gap-0.5", supportClass)}>
        {noData ? (
          <span className="font-semibold">No data</span>
        ) : (
          <TextValue data={data} compact={compact} onRefreshPlugin={onRefreshPlugin} />
        )}
        {!noData && data.textSecondary ? (
          <span className="truncate text-[11px] text-muted-foreground" title={data.textSecondary}>{data.textSecondary}</span>
        ) : null}
      </div>
    </div>
  )
}
