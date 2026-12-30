import { cn } from "@/lib/utils"

/** The rounded period switch at the top of a card or screen. */
export function PeriodSegments<T extends string>({
  options,
  selected,
  labels,
  ariaLabels,
  compact,
  className,
  onSelect,
}: {
  options: readonly T[]
  selected: T
  labels?: Partial<Record<T, string>>
  ariaLabels?: Partial<Record<T, string>>
  compact?: boolean
  className?: string
  onSelect: (option: T) => void
}) {
  return (
    <div className={cn("flex rounded-full bg-segment p-[3px]", className)} role="group" aria-label="Period">
      {options.map((option) => (
        <button
          key={option}
          type="button"
          aria-pressed={option === selected}
          aria-label={ariaLabels?.[option]}
          className={cn(
            "min-w-0 flex-1 truncate rounded-full px-1.5 text-[13px] transition-colors outline-none focus-visible:ring-2 focus-visible:ring-ring",
            compact ? "py-[3px]" : "py-[5px]",
            option === selected
              ? "bg-segment-selected font-semibold text-foreground ring-1 ring-hairline shadow-[0_1px_3px_rgba(0,0,0,0.18)]"
              : "font-medium text-muted-foreground hover:text-foreground",
          )}
          onClick={() => onSelect(option)}
        >
          {labels?.[option] ?? option}
        </button>
      ))}
    </div>
  )
}
