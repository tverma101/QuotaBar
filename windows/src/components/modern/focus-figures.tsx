import { ArrowUpDown } from "lucide-react"
import { cn } from "@/lib/utils"

export type FocusFigure = { main: string; unit: string }

/** A card's two headline figures as one button: the first is large, and a click trades their places. */
export function FocusFigures({
  figures,
  label,
  compact,
  dense,
  onSwap,
  ...rest
}: {
  figures: [FocusFigure, FocusFigure]
  label: string
  compact?: boolean
  /** The dashboard card, where a chart sits beside the figures. */
  dense?: boolean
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
              key={index}
              data-figure={focused ? "focused" : "companion"}
              className={cn("flex items-baseline gap-1.5 truncate leading-tight", !focused && "text-muted-foreground")}
            >
              <span
                className={cn(
                  "tabular-nums",
                  focused ? cn("font-light tracking-[-0.03em]", dense ? "text-[27px]" : compact ? "text-[28px]" : "text-[34px]") : dense ? "text-[12px]" : "text-[16px]",
                )}
              >
                {figure.main}
              </span>
              <span className={cn("text-muted-foreground", focused && !dense ? "text-[13px]" : "text-[12px]")}>{figure.unit}</span>
              {dense && !focused ? <ArrowUpDown className="size-3 shrink-0 self-center" strokeWidth={2} aria-hidden /> : null}
            </span>
          )
        })}
      </span>
      {dense ? null : <ArrowUpDown className="mb-[3px] size-3.5 shrink-0 text-muted-foreground" strokeWidth={2} aria-hidden />}
    </button>
  )
}
