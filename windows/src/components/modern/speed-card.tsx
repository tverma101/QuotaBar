import { ModelName } from "@/components/modern/model-name"
import { useModelLabels } from "@/stores/model-name-store"
import { useState, type ReactNode } from "react"
import { ArrowDown, ArrowUp, ChevronDown, ChevronUp, Info } from "lucide-react"
import { FocusFigures, type FocusFigure } from "@/components/modern/focus-figures"
import { GroupCard, ProviderGlyph } from "@/components/modern/mac-ui"
import { SpeedCurveChart } from "@/components/modern/speed-curve"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import {
  SPEED_FOCUS_TITLE,
  SPEED_SOURCES,
  formatReading,
  formatResponses,
  otherFocus,
  shownModel,
  speedUnit,
  type SpeedAnalytics,
  type SpeedFocus,
  type SpeedModel,
  type SpeedReading,
  type SpeedSource,
} from "@/lib/generation-speed"
import { formatCountNumber } from "@/lib/locale-format"
import { DEFAULT_TOKEN_SPEED_MODEL_LIMIT } from "@/lib/settings"
import { cn } from "@/lib/utils"
import { useGenerationSpeedStore } from "@/stores/generation-speed-store"

/** One tool's speed, one model at a time: tap a model's row to show its figures and line. */
export function SpeedCard({
  source,
  customTitle,
  customId,
  iconUrl,
  issue,
  analytics,
  focus,
  compact,
  controls,
  onSwap,
}: {
  source?: SpeedSource
  customTitle?: string
  customId?: string
  iconUrl?: string
  issue: SpeedReading["issue"]
  analytics: SpeedAnalytics
  focus: SpeedFocus
  compact?: boolean
  controls?: ReactNode
  onSwap: () => void
}) {
  const modelLimit = useGenerationSpeedStore((state) => state.modelLimit) ?? DEFAULT_TOKEN_SPEED_MODEL_LIMIT
  const [pickedId, setPickedId] = useState<string | null>(null)
  const [showsAll, setShowsAll] = useState(false)
  const nameSource = customId ? `custom/${customId}` : source === "zcode" ? "zai" : source ?? ""
  const label = useModelLabels(nameSource)
  const { models } = analytics
  const hasEstimates = models.some((model) => model.estimated)
  const shown = shownModel(models, pickedId)
  if (!shown) return null

  const { title, timing } = source ? SPEED_SOURCES[source] : {
    title: customTitle,
    timing: "Timed from the first output token to completion in locally submitted receipts.",
  }
  const typical = shown[focus]
  const highest = Math.max(...models.map((model) => model[focus] ?? 0))
  const figure = (metric: SpeedFocus): FocusFigure => ({
    main: formatReading(shown[metric], metric),
    unit: metric === "speed" ? speedUnit(source, shown) : "avg response",
  })
  const companion = otherFocus(focus)
  const note = [
    timing,
    "Each point on the line covers the replies that finished around then.",
    hasEstimates
      ? "Speeds marked est. leave out the wait before writing, prompt reading included, which is estimated from the model’s replies once there are 80. Response time still counts it."
      : null,
  ].filter((part) => part != null).join(" ")

  return (
    <GroupCard className="px-[14px] py-[12px]">
      <section aria-label={title}>
        <header className="flex items-center gap-[7px]">
          <ProviderGlyph iconUrl={iconUrl} size={compact ? 14 : 16} className="text-foreground/85" />
          <h3 className={cn("min-w-0 truncate font-semibold", compact ? "text-[14px]" : "text-[15px]")}>{title}</h3>
          <span className="ml-auto shrink-0 text-[12px] tabular-nums text-muted-foreground">{formatResponses(analytics.samples)}</span>
          <Tooltip>
            <TooltipTrigger
              render={(props) => (
                <span {...props} className="flex shrink-0 cursor-default text-muted-foreground" aria-label={`Timing: ${note}`}>
                  <Info className="size-3.5" strokeWidth={1.75} />
                </span>
              )}
            />
            <TooltipContent side="top" className="max-w-[240px] text-xs">{note}</TooltipContent>
          </Tooltip>
        </header>
        {controls}
        {issue === "unavailable" ? (
          <p className="mt-0.5 text-[12px] text-amber-600 dark:text-amber-400">Some history couldn’t be read.</p>
        ) : null}

        <div className="mt-2 flex items-baseline justify-between gap-2 text-[12px] text-muted-foreground">
          <ModelName key={nameSource + shown.id} source={nameSource} model={shown.id} automatic={shown.name} requested={shown.requested} />
          <ChangeBadge change={shown.change} />
        </div>
        <FocusFigures
          figures={[figure(focus), figure(companion)]}
          label={`${[focus, companion].map((metric) => `${SPEED_FOCUS_TITLE[metric]} ${figure(metric).main}${metric === "speed" ? ` ${figure(metric).unit}` : ""}`).join(", ")}. Swap Focus to ${SPEED_FOCUS_TITLE[companion]}`}
          compact={compact}
          onSwap={onSwap}
        />

        {models.length > 1 ? (
          <div className={cn("mt-[10px] flex flex-col", compact ? "gap-[6px]" : "gap-[8px]")}>
            {(showsAll ? models : models.slice(0, modelLimit)).map((model) => (
              <ModelRow key={model.id} model={model} label={label(model.id, model.name)} focus={focus} highest={highest} shown={model.id === shown.id}
                countsWaiting={hasEstimates && !model.estimated}
                onPick={() => setPickedId(model.id)} />
            ))}
            {models.length > modelLimit ? (
              <button
                type="button"
                aria-expanded={showsAll}
                className="flex items-center justify-center gap-1 rounded-[4px] py-0.5 font-mono text-[9.5px] font-semibold uppercase tracking-[0.9px] text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                onClick={() => setShowsAll((all) => !all)}
              >
                {showsAll ? "Fewer Models" : `All ${models.length} Models`}
                {showsAll ? <ChevronUp className="size-3" strokeWidth={2.5} aria-hidden /> : <ChevronDown className="size-3" strokeWidth={2.5} aria-hidden />}
              </button>
            ) : null}
          </div>
        ) : null}

        {typical != null && shown.curve.extremes(focus) ? (
          <div className="mt-[10px]">
            <SpeedCurveChart curve={shown.curve} focus={focus} typical={typical} />
          </div>
        ) : null}
      </section>
    </GroupCard>
  )
}

/** One model on one line, over a bar that places it against the card's highest. */
function ModelRow({
  model,
  label,
  focus,
  highest,
  shown,
  countsWaiting,
  onPick,
}: {
  model: SpeedModel
  label: string
  focus: SpeedFocus
  highest: number
  shown: boolean
  /** Whether this speed counts waiting while others in the card leave it out. */
  countsWaiting: boolean
  onPick: () => void
}) {
  const value = model[focus]
  return (
    <button
      type="button"
      aria-pressed={shown}
      className="block w-full rounded-[4px] text-left outline-none focus-visible:ring-2 focus-visible:ring-ring"
      onClick={onPick}
    >
      <span className="flex items-baseline gap-2 text-[13px] tabular-nums">
        <span className={cn("min-w-0 truncate", shown && "font-semibold")} title={label}>{label}</span>
        <span className="shrink-0 text-[12px] text-muted-foreground">
          {formatCountNumber(model.samples)}{model.requested ? " · requested" : ""}{countsWaiting ? " · incl. wait" : ""}
        </span>
        <span className="ml-auto shrink-0 font-medium">{formatReading(value, focus)}</span>
        <span className="w-[44px] shrink-0 text-right text-[12px] text-muted-foreground">
          {formatReading(model[otherFocus(focus)], otherFocus(focus))}
        </span>
      </span>
      <span aria-hidden className="mt-[4px] block h-[3px] overflow-hidden rounded-full bg-track">
        <span
          className={cn("block h-full min-w-[3px] rounded-full bg-meter-normal transition-opacity", !shown && "opacity-40")}
          style={{ width: `${highest > 0 && value != null ? (value / highest) * 100 : 0}%` }}
        />
      </span>
    </button>
  )
}

/** "↑ 12% vs Yesterday", green when faster and amber when slower. */
function ChangeBadge({ change }: { change: number | null }) {
  if (change == null) return null
  const percent = Math.round(Math.abs(change) * 100)
  if (percent === 0) return <span className="shrink-0">Same as Yesterday</span>
  const Arrow = change > 0 ? ArrowUp : ArrowDown
  return (
    <span className={cn("flex shrink-0 items-center gap-0.5 tabular-nums", change > 0 ? "text-green-500" : "text-amber-600 dark:text-amber-400")}>
      <Arrow className="size-3" strokeWidth={2.5} aria-hidden />
      <span className="sr-only">{change > 0 ? "Faster by" : "Slower by"}</span>
      {percent}% vs Yesterday
    </span>
  )
}
