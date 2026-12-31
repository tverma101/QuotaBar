import { useModelLabels } from "@/stores/model-name-store"
import { speedSourceFor } from "@/lib/generation-speed"
import { memo, useMemo, useState } from "react"
import { ChevronDown, ChevronRight } from "lucide-react"
import { GroupCard, ProviderGlyph, SectionHeader } from "@/components/modern/mac-ui"
import { useSpendFocus } from "@/hooks/app/use-spend-focus"
import { formatCompactMoney, formatMoney } from "@/lib/locale-format"
import { providerFamily } from "@/lib/provider-family"
import { adaptiveTotalSpendColor, type TotalSpendMetric } from "@/lib/total-spend"
import { isEstimatedUsageCost, type UsageDailyRow } from "@/lib/usage-daily"
import {
  formatCompactTokens, summarizeUsageHistory,
  type ModelFilter, type UsageHistoryProvider, type UsagePeriodTotal,
} from "@/lib/usage-history-summary"

const money = (usd: number) => formatMoney(usd, { sourceCurrency: "USD" })

/** Differing older Antigravity records leave a token floor and an uncertain cost. */
const isLowerBound = (total: UsagePeriodTotal) => Boolean(total.tokensLowerBound || total.historyOverlap)
const costMark = (total: UsagePeriodTotal) => total.historyOverlap ? "~"
  : `${total.costIncomplete ? "≥" : ""}${total.hasEstimatedCost ? "≈" : ""}`

function costText(total: UsagePeriodTotal): string {
  if (!total.costKnown) return "No cost data"
  return `${costMark(total)}${money(total.cost)}`
}

function tokensText(total: UsagePeriodTotal): string {
  return `${isLowerBound(total) ? "≥" : ""}${formatCompactTokens(total.tokens, isLowerBound(total))} tokens`
}

/** Both amounts as text, the one in focus first. */
function amounts(total: UsagePeriodTotal, focus: TotalSpendMetric): [string, string] {
  return focus === "cost" ? [costText(total), tokensText(total)] : [tokensText(total), costText(total)]
}

function PeriodColumn({ title, total, focus }: { title: string; total: UsagePeriodTotal; focus: TotalSpendMetric }) {
  // Three columns share the card's width, so these are the compact amounts.
  const tokens = <>{isLowerBound(total) && "≥"}{formatCompactTokens(total.tokens, isLowerBound(total))} <span className="text-[11px] font-normal text-muted-foreground">tok</span></>
  const cost = total.costKnown ? `${costMark(total)}${formatCompactMoney(total.cost)}` : "No cost data"
  const [lead, other] = focus === "cost" ? [cost, tokens] : [tokens, cost]
  return (
    <div className="min-w-0 flex-1">
      <p className="truncate font-mono text-[9px] font-medium uppercase tracking-[0.2px] text-muted-foreground">{title}</p>
      <p className="truncate text-[15px] font-semibold leading-[19px] tabular-nums">{lead}</p>
      <p className="truncate text-[11px] text-muted-foreground tabular-nums">{other}</p>
    </div>
  )
}

/** One provider's totals. When several accounts share the card, its name opens each account's own. */
function ProviderCard({ provider, focus, iconUrl, onModel }: {
  provider: UsageHistoryProvider
  focus: TotalSpendMetric
  iconUrl?: string
  onModel?: (model: ModelFilter) => void
}) {
  const [expanded, setExpanded] = useState(false)
  const [lead, other] = amounts(provider, focus)
  const Chevron = expanded ? ChevronDown : ChevronRight
  const hasAccounts = provider.accounts.length > 0
  const header = (
    <>
      <span className="flex items-center gap-[6px]">
        <ProviderGlyph iconUrl={iconUrl} size={14} className="text-foreground/85" />
        <span className="flex min-w-0 flex-1 items-center gap-1 text-[13.5px] font-semibold">
          <span className="truncate" title={provider.displayName}>{provider.displayName}</span>
          {hasAccounts ? <Chevron className="size-3.5 shrink-0 text-muted-foreground" strokeWidth={2.5} aria-hidden /> : null}
        </span>
        <span className="shrink-0 text-[14px] font-semibold tabular-nums">{lead}</span>
      </span>
      <span className="block pl-[20px] text-[11px] text-muted-foreground tabular-nums">
        {other}
        {hasAccounts ? ` · ${provider.accounts.length} accounts` : null}
      </span>
    </>
  )
  return (
    <GroupCard className="px-[12px] py-[8px]">
      {hasAccounts ? (
        <button
          type="button"
          aria-expanded={expanded}
          className="block w-full rounded-[6px] text-left outline-none focus-visible:ring-2 focus-visible:ring-ring"
          onClick={() => setExpanded((open) => !open)}
        >
          {header}
        </button>
      ) : (
        header
      )}
      {expanded ? (
        <ul className="mt-2 space-y-[6px] pl-4 text-[12px]">
          {provider.accounts.map((account) => {
            const [accountLead, accountOther] = amounts(account, focus)
            return (
              <li key={account.instanceId} className="flex items-baseline gap-2 tabular-nums">
                <span className="min-w-0 flex-1 truncate" title={account.displayName}>{account.displayName}</span>
                <span className="shrink-0">{accountLead}</span>
                <span className="shrink-0 text-right text-[11px] text-muted-foreground">{accountOther}</span>
              </li>
            )
          })}
        </ul>
      ) : null}
      {provider.models.length > 0 && onModel && (
        <ModelBreakdown provider={provider} focus={focus} onModel={onModel} />
      )}
    </GroupCard>
  )
}

const MODEL_LIMIT = 4

function ModelBreakdown({ provider, focus, onModel }: {
  provider: UsageHistoryProvider
  focus: TotalSpendMetric
  onModel: (model: ModelFilter) => void
}) {
  const [all, setAll] = useState(false)
  const family = providerFamily(provider.instanceId)
  const source = speedSourceFor(family)
  const label = useModelLabels(source === "zcode" ? "zai" : source ?? family)
  const color = adaptiveTotalSpendColor(family)
  const byCost = focus === "cost" && provider.cost > 0
  const models = byCost ? [...provider.models].sort((a, b) => b.cost - a.cost) : provider.models
  const missing = provider.tokens - models.reduce((sum, model) => sum + model.tokens, 0)
  return (
    <div className="mt-[7px] border-t border-border pt-[6px]">
      <p className="font-mono text-[9px] font-medium uppercase tracking-[0.2px] text-muted-foreground">Filter by Model</p>
      {(all ? models : models.slice(0, MODEL_LIMIT)).map(model => {
        const share = byCost ? model.cost / provider.cost : model.tokens / Math.max(1, provider.tokens)
        const [lead, other] = amounts(model, focus)
        const name = label(model.id, model.label)
        return (
          <button type="button" key={model.id} onClick={() => onModel({ family, id: model.id })}
            aria-label={`Filter by ${name === model.label ? model.id : name}, ${lead}, ${other}`}
            className="group block w-full rounded py-1 text-left text-[12px] focus-visible:ring-2 focus-visible:ring-ring">
            <span className="flex items-baseline gap-2">
              <span className="min-w-0 flex-1 break-all font-medium group-hover:underline">{name}</span>
              <span className="shrink-0 font-semibold tabular-nums">{lead}</span>
            </span>
            <span className="mt-0.5 flex items-center gap-2">
              <span className="h-1 flex-1 overflow-hidden rounded-full bg-track" aria-hidden>
                <span className="block h-full rounded-full" style={{ backgroundColor: color, width: `${Math.min(1, share) * 100}%` }} />
              </span>
              <span className="text-[11px] tabular-nums text-muted-foreground">{other}</span>
            </span>
          </button>
        )
      })}
      {models.length > MODEL_LIMIT && (
        <button type="button" aria-expanded={all} onClick={() => setAll(now => !now)}
          className="rounded py-1 text-[12px] font-medium focus-visible:ring-2 focus-visible:ring-ring">
          {all ? "Show Less" : `Show All ${models.length} Models`}
        </button>
      )}
      {missing > 0 && <p className="mt-1 text-[11px] text-muted-foreground">{formatCompactTokens(missing)} tokens without model detail</p>}
    </div>
  )
}

/** Chart hover never recomputes account or model totals. Only the committed selection changes rows. */
export const UsageHistoryDetails = memo(function UsageHistoryDetails({ rows, day, title, pinned, iconFor, onModel }: {
  rows: UsageDailyRow[]
  day: number
  title: string
  pinned: boolean
  iconFor?: (id: string) => string | undefined
  onModel?: (model: ModelFilter) => void
}) {
  const { focus } = useSpendFocus()
  const summary = useMemo(() => summarizeUsageHistory(rows, new Date(day)), [rows, day])
  const providers = focus === "tokens" ? [...summary.providers].sort((a, b) => b.tokens - a.tokens) : summary.providers
  if (!providers.length) return null
  return (
    <>
      {!pinned && (
        <GroupCard className="flex gap-3 px-[12px] py-[8px]">
          <PeriodColumn title="Today" total={summary.today} focus={focus} />
          <PeriodColumn title="7 Days" total={summary.days7} focus={focus} />
          <PeriodColumn title="30 Days" total={summary.days30} focus={focus} />
        </GroupCard>
      )}
      <section aria-label={`Breakdown for ${title}`} className="flex flex-col gap-[8px]">
        <SectionHeader className="flex items-baseline justify-between gap-2 pb-0">
          Providers <span>{title}</span>
        </SectionHeader>
        {providers.map(provider => (
          <ProviderCard key={provider.instanceId} provider={provider} focus={focus}
            iconUrl={iconFor?.(provider.instanceId)} onModel={onModel} />
        ))}
      </section>
      {rows.some(row => row.source === "antigravity_legacy_overlap") && (
        <p className="px-2 text-[11px] text-muted-foreground">Overlapping older Antigravity records differ. Token counts are lower bounds; costs come from the selected observation and are uncertain. Export includes original records.</p>
      )}
      <p className="px-2 text-[11px] text-muted-foreground">
        {rows.some(row => !isEstimatedUsageCost(row) && row.costUsd != null && Number.isFinite(row.costUsd))
          ? "Includes recorded provider billing where available; ≈ marks estimates or unverified costs."
          : "Costs are estimates or unverified, not confirmed provider billing."}
      </p>
    </>
  )
})
