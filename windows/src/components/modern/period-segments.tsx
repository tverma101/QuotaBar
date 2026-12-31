import { ChevronDown } from "lucide-react"
import { cn } from "@/lib/utils"

/** The period switch at the top of a card or screen. Its corners follow the panel style. */
export function PeriodSegments<T extends string>({
  options,
  selected,
  labels,
  ariaLabels,
  compact,
  className,
  fitLabels,
  menuOpen,
  onSelect,
}: {
  options: readonly T[]
  selected: T
  labels?: Partial<Record<T, string>>
  ariaLabels?: Partial<Record<T, string>>
  compact?: boolean
  className?: string
  /** Size each period to its label, for narrow cards. */
  fitLabels?: boolean
  /** Set when pressing the selected period opens a menu; says whether it is open. */
  menuOpen?: boolean
  onSelect: (option: T) => void
}) {
  return (
    <div className={cn("modern-segments flex p-[2px]", className)} role="group" aria-label="Period">
      {options.map((option) => (
        <button
          key={option}
          type="button"
          aria-pressed={option === selected}
          aria-haspopup={option === selected && menuOpen !== undefined ? "dialog" : undefined}
          aria-expanded={option === selected ? menuOpen : undefined}
          aria-label={ariaLabels?.[option]}
          className={cn(
            fitLabels ? "flex-auto px-[3px]" : "flex-1 px-1",
            "modern-segment min-w-0 truncate text-[11.5px] font-medium transition-colors outline-none focus-visible:ring-2 focus-visible:ring-ring",
            compact ? "h-[20px]" : "h-[22px]",
            option === selected
              ? "text-foreground"
              : "text-muted-foreground hover:text-foreground",
          )}
          onClick={() => onSelect(option)}
        >
          {labels?.[option] ?? option}
          {option === selected && menuOpen !== undefined
            ? <ChevronDown className="ml-[2px] inline size-[10px]" strokeWidth={2.5} aria-hidden /> : null}
        </button>
      ))}
    </div>
  )
}
