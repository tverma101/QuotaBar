import type { ReactNode } from "react"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import { formatMoney } from "@/lib/locale-format"
import type { ModelSpendBreakdown } from "@/lib/plugin-types"
import { cn } from "@/lib/utils"

/** An amount that lists its models on hover, or plain text when the provider reports none. */
export function SpendBreakdown({ rows, className, children }: {
  rows?: ModelSpendBreakdown[]
  className?: string
  children: ReactNode
}) {
  if (!rows?.length) return <span className={className}>{children}</span>
  const incomplete = rows.some((row) => row.costUsd == null || row.costIncomplete)
  return (
    <Tooltip>
      <TooltipTrigger render={(props) => <span {...props} className={cn("cursor-default", className)}>{children}</span>} />
      <TooltipContent side="left" className="max-w-xs p-2">
        <p className="mb-1.5 text-[10px] font-medium text-muted-foreground">By model</p>
        <ul className="space-y-1">
          {rows.map((row) => (
            <li key={row.model} className="flex justify-between gap-3 text-xs">
              <span className="truncate" title={row.model}>{row.model}</span>
              <span className="shrink-0 tabular-nums">
                {row.percent}%
                {row.costUsd != null
                  ? ` · ${row.costIncomplete ? "≥" : ""}${formatMoney(row.costUsd, { sourceCurrency: "USD" })}`
                  : ""}
              </span>
            </li>
          ))}
        </ul>
        {incomplete ? <p className="mt-1.5 text-[10px] text-muted-foreground">Cost excludes unpriced usage.</p> : null}
      </TooltipContent>
    </Tooltip>
  )
}
