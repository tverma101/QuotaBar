import { cn } from "@/lib/utils"

export type ShareBarSlice = {
  id: string
  color: string
  value: number
}

/** Share of the total per value, floored to a minimum sliver and renormalized to sum to 1. */
export function shareBarShares(values: number[], minShare = 0.02): number[] {
  const total = values.reduce((sum, value) => sum + Math.max(0, value), 0)
  if (total <= 0) return values.map(() => 0)
  const floored = values.map((value) => Math.max(Math.max(0, value) / total, value > 0 ? minShare : 0))
  const flooredTotal = floored.reduce((sum, share) => sum + share, 0)
  return floored.map((share) => share / flooredTotal)
}

/**
 * Thin segmented share bar: 6px tall, 2px gaps and radii, every segment at
 * least a 2% sliver. Mirrors the macOS Tokens card share bar.
 */
export function ShareBar({ slices, className }: { slices: ShareBarSlice[]; className?: string }) {
  const visible = slices.filter((slice) => slice.value > 0)
  const shares = shareBarShares(visible.map((slice) => slice.value))
  return (
    <div aria-hidden className={cn("flex h-[6px] gap-[2px]", className)}>
      {visible.map((slice, index) => (
        <div
          key={slice.id}
          className="h-full min-w-0 rounded-[2px]"
          style={{ flexGrow: shares[index], flexBasis: 0, backgroundColor: slice.color }}
        />
      ))}
    </div>
  )
}
