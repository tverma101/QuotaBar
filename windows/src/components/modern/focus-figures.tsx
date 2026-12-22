import { ArrowUpDown } from "lucide-react"
import { cn } from "@/lib/utils"

export type FocusFigure = { main: string; unit: string }

/** A card's two headline figures as one button: the first is large, and a click trades their places. */
export function FocusFigures({
  figures,
  label,
  compact,
  onSwap,
  ...rest
}: {
  figures: [FocusFigure, FocusFigure]
  label: string
  compact?: boolean
  onSwap: () => void
}) {
  return (
    <button
      {...rest}
      type="button"
      aria-label={label}
      className="flex w-full items-end justify-between gap-2 rounded-[6px] text-left outline-none focus-visible:ring-2 focus-visible:ring-ring"
      onClick={onSwap}
    >
      <span className="min-w-0">
        {figures.map((figure, index) => {
          const focused = index === 0
          return (
            <span
              key={figure.unit}
              data-figure={focused ? "focused" : "companion"}
              className={cn("flex items-baseline gap-1.5 truncate leading-tight", !focused && "text-muted-foreground")}
            >
              <span
                className={cn(
                  "tabular-nums",
                  focused ? cn("font-light tracking-[-0.03em]", compact ? "text-[28px]" : "text-[34px]") : "text-[16px]",
                )}
              >
                {figure.main}
              </span>
              <span className={cn("text-muted-foreground", focused ? "text-[13px]" : "text-[12px]")}>{figure.unit}</span>
            </span>
          )
        })}
      </span>
      <ArrowUpDown className="mb-[3px] size-3.5 shrink-0 text-muted-foreground" strokeWidth={2} aria-hidden />
    </button>
  )
}
