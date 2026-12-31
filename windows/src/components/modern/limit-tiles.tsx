import { MotionNumber } from "@/components/motion-number"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import { displayMetricLabel } from "@/lib/metric-display"
import {
  healthyPaceText,
  meterFillFraction,
  meterSeverity,
  meterState,
  meterWarningText,
  paceTickFraction,
  type MeterSeverity,
} from "@/lib/meter-state"
import type { DisplayMode } from "@/lib/settings"
import { cn } from "@/lib/utils"
import type { WidgetData } from "@/lib/widget-data"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

const FILL: Record<MeterSeverity, string> = {
  normal: "bg-meter-normal",
  warning: "bg-meter-warning",
  critical: "bg-meter-critical",
}

export const MONO_LABEL = "font-mono text-[9px] font-medium uppercase leading-none tracking-[0.2px] text-muted-foreground"

function Meter({ fraction, severity, tick }: { fraction: number; severity: MeterSeverity | null; tick: number | null }) {
  return (
    <span className="relative block h-[3px] w-full rounded-full bg-track" data-severity={severity ?? "none"}>
      {severity ? (
        <span
          className={cn("block h-full rounded-full transition-[width] duration-300 ease-out", FILL[severity])}
          style={{ width: `${Math.round(fraction * 1000) / 10}%` }}
        />
      ) : null}
      {tick != null ? (
        <span
          aria-hidden
          className="absolute -inset-y-[2px] w-[1.5px] -translate-x-1/2 bg-foreground"
          style={{ left: `${Math.round(tick * 1000) / 10}%` }}
        />
      ) : null}
    </span>
  )
}

type LimitTilesProps = {
  metrics: WidgetData[]
  /** Used/Left framing of the meter fill (Settings → Show Usage As). */
  displayMode?: DisplayMode
  nowMs?: number
  onToggleResetTime?: () => void
}

/** A provider's limits side by side, each a name, a percent and a bar. One limit takes a single line. */
export function LimitTiles({ metrics, displayMode = "left", nowMs = Date.now(), onToggleResetTime }: LimitTilesProps) {
  const alwaysShowPacing = useUsagePresentationStore((state) => state.alwaysShowPacing)
  if (metrics.length === 0) return null
  const columns = metrics.length === 1 ? 1 : metrics.length === 2 || metrics.length === 4 || alwaysShowPacing ? 2 : 3
  return (
    <div
      className={cn("grid gap-x-[12px] gap-y-[8px]", columns === 3 ? "grid-cols-3" : columns === 2 ? "grid-cols-2" : "grid-cols-1")}
      data-limit-tiles={columns}
    >
      {metrics.map((metric) => (
        <LimitTile key={metric.metricId} data={metric} inline={columns === 1} displayMode={displayMode} nowMs={nowMs}
          alwaysShowPacing={alwaysShowPacing} onToggleResetTime={onToggleResetTime} />
      ))}
    </div>
  )
}

function LimitTile({ data, inline, displayMode, nowMs, alwaysShowPacing, onToggleResetTime }: {
  data: WidgetData
  inline: boolean
  displayMode: DisplayMode
  nowMs: number
  alwaysShowPacing: boolean
  onToggleResetTime?: () => void
}) {
  const label = displayMetricLabel(data.label)
  const state = meterState(data, nowMs)
  const severity = meterSeverity(state)
  const hasReading = state.kind !== "noData"
  const reset = hasReading ? data.textSecondary : null
  const limit = data.format && data.format !== "percent" && data.limitText ? `${data.limitText} limit` : null
  const canToggle = Boolean(reset && onToggleResetTime && Number.isFinite(Date.parse(data.resetsAt ?? "")))
  const pace = alwaysShowPacing && state.kind === "healthy" ? healthyPaceText(data, nowMs) : null
  // Timing waits for hover, keyboard focus or a screen reader; the bar's color already carries the verdict.
  const details = hasReading
    ? [data.textValue, limit, meterWarningText(state), reset].filter((part) => part != null)
    : ["No data"]

  const name = <span className={cn(MONO_LABEL, "truncate", inline ? "max-w-[96px] shrink-0" : "min-w-0")}>{label}</span>
  const value = (
    <span
      className={cn("min-w-0 truncate font-semibold leading-none tabular-nums", data.format === "percent" ? "shrink-0 text-[13px]" : "text-[12px]",
        severity === "critical" && "text-meter-critical")}
    >
      {hasReading && data.textValue ? <MotionNumber value={data.textValue.replace(/ left$/, "")} className="motion-number" /> : "—"}
    </span>
  )
  const meter = (
    <Meter fraction={meterFillFraction(data, displayMode)} severity={severity}
      tick={paceTickFraction(data, state, displayMode, nowMs, alwaysShowPacing)} />
  )
  return (
    <Tooltip>
      <TooltipTrigger
        render={(props) => (
          <button
            {...props}
            type="button"
            aria-label={`${label}: ${details.join(". ")}${canToggle ? ". Switch reset time format" : ""}`}
            className="block w-full min-w-0 cursor-default rounded-[3px] text-left outline-none focus-visible:ring-2 focus-visible:ring-ring"
            data-metric-row="bounded"
            onClick={canToggle ? onToggleResetTime : undefined}
          >
            {inline ? (
              <span className="flex items-center gap-[8px]">{name}<span className="min-w-[40px] flex-1">{meter}</span>{value}</span>
            ) : (
              <>
                <span className="mb-[5px] flex items-baseline justify-between gap-1.5">{name}{value}</span>
                {meter}
              </>
            )}
            {pace ? <span className="mt-[4px] block truncate text-[10.5px] leading-[13px] text-muted-foreground">{pace}</span> : null}
          </button>
        )}
      />
      <TooltipContent side="top" className="max-w-[220px] text-xs">
        <span className="font-medium">{label}</span>
        {details.map((part) => <span key={part} className="block tabular-nums">{part}</span>)}
      </TooltipContent>
    </Tooltip>
  )
}
