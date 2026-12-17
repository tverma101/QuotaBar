import type { ReactNode } from "react"
import { Flame } from "lucide-react"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import { RateLimitResetsValue } from "@/components/rate-limit-resets-popover"
import { UsageSparkline, isValidTrendPoint } from "@/components/usage-sparkline"
import type { WidgetData } from "@/lib/widget-data"
import type { DisplayMode } from "@/lib/settings"
import { displayMetricLabel, spendTileTitle } from "@/lib/metric-display"
import {
  meterFillFraction,
  meterSeverity,
  meterState,
  meterWarningText,
  paceTickFraction,
  type MeterSeverity,
} from "@/lib/meter-state"
import { formatMoney } from "@/lib/locale-format"
import { cn } from "@/lib/utils"
import { MotionNumber } from "@/components/motion-number"

const EXPIRY_DOT: Record<string, string> = {
  normal: "bg-meter-normal",
  warning: "bg-meter-warning",
  critical: "bg-meter-critical",
}

const SEVERITY_FILL: Record<MeterSeverity, string> = {
  normal: "bg-meter-normal",
  warning: "bg-meter-warning",
  critical: "bg-meter-critical",
}

const SEVERITY_TEXT: Record<MeterSeverity, string> = {
  normal: "text-meter-normal",
  warning: "text-meter-warning",
  critical: "text-meter-critical",
}

const SPEND_LABELS = new Set(["today", "yesterday", "last 7 days", "last 30 days"])

type WidgetRowProps = {
  data: WidgetData
  compact?: boolean
  className?: string
  onRefreshPlugin?: (pluginId: string) => void
  /** Used/Left framing of the meter fill (Settings → Show Usage As). */
  displayMode?: DisplayMode
  nowMs?: number
  /** A text row directly under another text row pulls up so spend rows read as one cluster. */
  condensedTop?: boolean
}

function BreakdownTooltip({
  breakdown,
  children,
  className,
}: {
  breakdown: NonNullable<WidgetData["modelBreakdown"]>
  children: ReactNode
  className?: string
}) {
  const priced = breakdown.filter((row) => row.costUsd != null && row.costUsd > 0)
  return (
    <Tooltip>
      <TooltipTrigger
        render={(props) => (
          <span
            {...props}
            className={cn(
              "min-w-0 cursor-default rounded-[6px] px-[7px] py-[4px] -mx-[7px] -my-[4px] transition-colors hover:bg-control",
              className,
              props.className,
            )}
          >
            {children}
          </span>
        )}
      />
      <TooltipContent side="left" className="max-w-xs p-2">
        <p className="text-[10px] font-medium text-muted-foreground mb-1.5">By model</p>
        <ul className="space-y-1">
          {breakdown.map((row) => (
            <li key={row.model} className="flex justify-between gap-3 text-xs">
              <span className="truncate" title={row.model}>
                {row.model}
              </span>
              <span className="shrink-0 tabular-nums">
                {row.percent}%
                {row.costUsd != null && row.costUsd > 0
                  ? ` · ${formatMoney(row.costUsd, { sourceCurrency: "USD" })}`
                  : ""}
              </span>
            </li>
          ))}
        </ul>
        {priced.length < breakdown.length ? (
          <p className="text-[10px] text-muted-foreground mt-1.5">
            Totals exclude unpriced models.
          </p>
        ) : null}
      </TooltipContent>
    </Tooltip>
  )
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
      <BreakdownTooltip breakdown={data.modelBreakdown}>
        <span className="tabular-nums truncate">{data.textValue}</span>
      </BreakdownTooltip>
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

/** macOS `DensitySetting.meterKnobSize`: the knob diameter is also the meter's height. */
const KNOB_SIZE = { regular: 10, compact: 8 }
/** Card-colored halo around the knob, so it separates cleanly from the track and a nearby tick. */
const KNOB_HALO = 2.5

/** Center of a 0…1 reading along the track, inset by the knob's radius at both ends (macOS `LineMeter`). */
const knobCenter = (fraction: number, knob: number) =>
  `calc(${knob / 2}px + ${Math.round(Math.min(Math.max(fraction, 0), 1) * 10000) / 10000} * (100% - ${knob}px))`

/** macOS `LineMeter`: a 2px track, a fill up to a knob that marks the reading, and the even-pace tick. */
function Meter({
  fraction,
  severity,
  tick,
  compact,
  label,
  valueText,
}: {
  fraction: number
  severity: MeterSeverity | null
  tick: number | null
  compact?: boolean
  label: string
  valueText: string
}) {
  const percent = Math.round(fraction * 1000) / 10
  const knob = compact ? KNOB_SIZE.compact : KNOB_SIZE.regular
  const center = knobCenter(fraction, knob)
  return (
    <div
      role={severity ? "meter" : undefined}
      aria-hidden={severity ? undefined : true}
      aria-label={severity ? label : undefined}
      aria-valuemin={severity ? 0 : undefined}
      aria-valuemax={severity ? 100 : undefined}
      aria-valuenow={severity ? percent : undefined}
      aria-valuetext={severity ? valueText : undefined}
      className="relative w-full"
      style={{ height: knob }}
      data-severity={severity ?? "none"}
    >
      <span aria-hidden className="absolute inset-x-0 top-1/2 h-[2px] -translate-y-1/2 rounded-full bg-track" />
      {severity ? (
        <span
          aria-hidden
          className={cn("absolute left-0 top-1/2 h-[2px] -translate-y-1/2 rounded-full transition-[width] duration-300 ease-out", SEVERITY_FILL[severity])}
          style={{ width: `max(2px, ${center})` }}
        />
      ) : null}
      {tick != null ? (
        <span
          aria-hidden
          data-meter-tick=""
          className="absolute top-1/2 w-[2px] -translate-x-1/2 -translate-y-1/2 rounded-full bg-muted-foreground"
          style={{ left: knobCenter(tick, knob), height: knob * 0.8 }}
        />
      ) : null}
      {severity ? (
        <span
          aria-hidden
          data-meter-knob=""
          className={cn("absolute top-0 -translate-x-1/2 rounded-full transition-[left] duration-300 ease-out", SEVERITY_FILL[severity])}
          style={{
            left: center,
            width: knob,
            height: knob,
            boxShadow: `0 0 0 ${KNOB_HALO}px var(--meter-halo, var(--surface))`,
          }}
        />
      ) : null}
    </div>
  )
}

/** "15% left" → ["15%", "left"]: macOS sets the mode word smaller and quieter than the reading. */
function headlineParts(text: string): { value: string; word: string | null } {
  const match = text.match(/^(.*\S)\s+(left|used)$/i)
  return match ? { value: match[1], word: match[2].toLowerCase() } : { value: text, word: null }
}

/** macOS `WidgetRowView.statParts`: "$4.12 · 1.2M tokens" → primary "$4.12", secondary "1.2M tokens". */
export function statParts(data: Pick<WidgetData, "textValue" | "textSecondary">): { primary: string; secondary: string | null } {
  const detail = data.textValue ?? ""
  const pieces = detail.split(" · ")
  if (pieces.length > 1) return { primary: pieces[0], secondary: pieces.slice(1).join(" · ") }
  return { primary: detail, secondary: data.textSecondary }
}

/**
 * One cell of a provider's spend strip (macOS `WidgetRowView.statCell`): a mono micro label over the
 * value, with any second value ("1.6B tokens") beneath. The list lays the cells side by side.
 */
export function StatCell({ data, compact }: { data: WidgetData; compact?: boolean }) {
  const hasData = !data.loading && data.kind !== "barChart" && Boolean(data.textValue)
  const { primary, secondary } = hasData ? statParts(data) : { primary: "No data", secondary: null }
  const title = spendTileTitle(displayMetricLabel(data.label))
  const showBreakdown = hasData && Boolean(data.modelBreakdown?.length)
  const value = (
    <span className="flex min-w-0 flex-col items-start gap-[2px]">
      <span
        className={cn(
          "max-w-full truncate font-medium tabular-nums",
          compact ? "text-[14px] leading-[17px]" : "text-[15px] leading-[18px]",
          hasData ? "text-foreground" : "text-muted-foreground",
        )}
        title={hasData ? primary : undefined}
      >
        {primary}
      </span>
      {secondary ? (
        <span
          className={cn("max-w-full truncate tabular-nums text-muted-foreground", compact ? "text-[9.5px] leading-[12.5px]" : "text-[10.5px] leading-[13.5px]")}
          title={secondary}
        >
          {secondary}
        </span>
      ) : null}
    </span>
  )
  return (
    <div className={cn("flex min-w-0 flex-col items-start", compact ? "gap-[3px]" : "gap-[4px]")} data-metric-row="stat">
      <span className="micro-label max-w-full truncate text-[9px] leading-[11.5px] text-muted-foreground" title={title}>{title}</span>
      {showBreakdown && data.modelBreakdown ? (
        <BreakdownTooltip breakdown={data.modelBreakdown} className="flex">{value}</BreakdownTooltip>
      ) : value}
    </div>
  )
}

export function WidgetRow({
  data,
  compact,
  className,
  onRefreshPlugin,
  displayMode = "left",
  nowMs = Date.now(),
  condensedTop,
}: WidgetRowProps) {
  const label = displayMetricLabel(data.label)
  // macOS DensitySetting: supporting text is 12pt (11pt Compact); labels sit a step above it.
  const footerClass = compact ? "text-[10.5px] leading-[13px]" : "text-[11.5px] leading-[14px]"
  const textRowSize = compact ? "text-[11.5px] leading-[14px]" : "text-[12.5px] leading-[15px]"

  if (data.kind === "barChart" && data.barChartPoints?.some(isValidTrendPoint)) {
    return (
      <div
        className={cn("px-4", condensedTop ? (compact ? "pt-[1px] pb-[4px]" : "pt-[2px] pb-[6px]") : compact ? "py-[4px]" : "py-[6px]", className)}
        data-metric-row="chart"
      >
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

  if (data.bounded) {
    const state = meterState(data, nowMs)
    const severity = meterSeverity(state)
    const warning = meterWarningText(state)
    const tick = paceTickFraction(data, state, displayMode, nowMs)
    const hasReading = state.kind !== "noData"
    const trailing = hasReading
      ? (data.textSecondary ?? (data.format && data.format !== "percent" && data.limitText ? `${data.limitText} limit` : null))
      : null
    const flame = state.kind === "spent" || state.kind === "runningOut"
    const { value, word } = hasReading && data.textValue ? headlineParts(data.textValue) : { value: "No data", word: null }
    const headline = (
      <span className="flex shrink-0 items-baseline gap-[3px] whitespace-nowrap">
        <span
          className={cn(
            "font-semibold tabular-nums",
            // SwiftUI's baseline-aligned label line is 19pt tall in Default (17pt Compact).
            compact ? "text-[13.5px] leading-[17px]" : "text-[15px] leading-[19px]",
            severity === "critical" ? "text-meter-critical" : hasReading ? "text-foreground" : "text-muted-foreground",
          )}
        >
          {hasReading ? <MotionNumber value={value} className="motion-number" /> : value}
        </span>
        {word ? <span className={cn("text-muted-foreground", compact ? "text-[11px] leading-[13px]" : "text-[12px] leading-[14px]")}>{word}</span> : null}
      </span>
    )
    const warningText = warning || flame ? (
      <span
        className={cn(
          "flex min-w-0 items-center gap-[3px]",
          severity && (flame || state.kind === "closeToLimit") ? SEVERITY_TEXT[severity] : "text-muted-foreground",
        )}
      >
        {flame && severity ? <Flame className="size-[11px] shrink-0 fill-current" aria-hidden /> : null}
        {warning && <span className="min-w-0 wrap-anywhere">{warning}</span>}
      </span>
    ) : null
    return (
      <div className={cn("px-4", compact ? "py-[6px]" : "py-[9px]", className)} data-metric-row="bounded">
        <div className={cn("flex flex-col", compact ? "gap-[6px]" : "gap-[7px]")}>
          <div className="flex min-w-0 items-baseline gap-2">
            <span
              className={cn("min-w-0 flex-1 truncate font-medium text-foreground", compact ? "text-[12px] leading-[15px]" : "text-[13px] leading-[16px]")}
              title={label}
            >
              {label}
            </span>
            {headline}
          </div>
          <Meter
            fraction={meterFillFraction(data, displayMode)}
            severity={severity}
            tick={tick}
            compact={compact}
            label={label}
            valueText={data.textValue ?? "Usage"}
          />
          {warningText || trailing ? (
            <div className={cn("flex min-w-0 flex-wrap items-baseline justify-between gap-x-[6px] gap-y-[3px] tabular-nums", footerClass)}>
              {warningText}
              {trailing ? <span className="ml-auto min-w-0 text-right text-muted-foreground" title={trailing}>{trailing}</span> : null}
            </div>
          ) : null}
        </div>
      </div>
    )
  }

  const noData = data.loading || data.kind === "barChart"
  return (
    <div
      className={cn(
        "flex items-baseline justify-between gap-[6px] px-4",
        condensedTop
          ? compact ? "pt-[1px] pb-[4px]" : "pt-[2px] pb-[6px]"
          : compact ? "py-[4px]" : "py-[6px]",
        className,
      )}
      data-metric-row="text"
    >
      <span className={cn("line-clamp-2 min-w-0 text-muted-foreground", textRowSize)} title={label}>{label}</span>
      <div className={cn("flex min-w-0 flex-col items-end gap-[2px] text-right text-foreground", textRowSize)}>
        {noData ? (
          <span className="text-muted-foreground">No data</span>
        ) : (
          <TextValue data={data} compact={compact} onRefreshPlugin={onRefreshPlugin} />
        )}
        {!noData && data.textSecondary ? (
          <span className="truncate text-[10px] leading-[12px] text-muted-foreground" title={data.textSecondary}>{data.textSecondary}</span>
        ) : null}
      </div>
    </div>
  )
}
