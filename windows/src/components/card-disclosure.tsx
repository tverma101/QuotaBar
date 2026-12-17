import { cn } from "@/lib/utils"

/**
 * The centered "MORE ⌄" / "LESS ⌃" control at the bottom of a provider card that reveals or hides
 * its On Demand metrics, between two hairline rules (macOS `WidgetGroupedListView.expandToggle`).
 */
export function CardDisclosure({
  expanded,
  onToggle,
  controls,
  providerName,
  compact,
  className,
  ruleClassName = "bg-hairline",
}: {
  expanded: boolean
  onToggle: () => void
  /** Id of the element holding the On Demand rows. */
  controls: string
  providerName: string
  compact?: boolean
  className?: string
  ruleClassName?: string
}) {
  return (
    <button
      type="button"
      aria-expanded={expanded}
      aria-controls={controls}
      // Every card carries one of these, so the name says whose metrics it reveals.
      aria-label={expanded ? `Show fewer ${providerName} metrics` : `Show more ${providerName} metrics`}
      onClick={onToggle}
      data-card-disclosure=""
      className={cn(
        "flex w-full items-center gap-2 px-4 text-muted-foreground transition-colors hover:text-foreground focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-ring",
        compact ? "min-h-[20px]" : "min-h-[22px]",
        className,
      )}
    >
      <span aria-hidden className={cn("h-px min-w-0 flex-1", ruleClassName)} />
      <span aria-hidden className="micro-label shrink-0 text-[9px]">{expanded ? "Less" : "More"}</span>
      {/* The bold 8pt `chevron.down` symbol: about 7pt wide, flipped when open. */}
      <svg
        aria-hidden
        viewBox="0 0 8 8"
        className={cn("size-2 shrink-0 transition-transform duration-200 motion-reduce:transition-none", expanded && "rotate-180")}
      >
        <path d="M0.6 2.6 4 6 7.4 2.6" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" />
      </svg>
      <span aria-hidden className={cn("h-px min-w-0 flex-1", ruleClassName)} />
    </button>
  )
}
