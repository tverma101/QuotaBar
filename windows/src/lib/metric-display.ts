/**
 * Presentation helpers shared by the Modern dashboard and Customize: the
 * title-cased label a row shows, and which metrics sit behind a provider's
 * "On Demand" caret by default (ported from macOS `DefaultLayout.expandedMetricIDs`).
 */

const LABEL_ALIASES: Record<string, string> = {
  "Daily quota": "Daily",
  "Extra usage balance": "Extra Balance",
  "Extra usage spent": "Extra Usage",
  "Grok Bot usage": "Grok Bot",
  "On-demand": "On-Demand",
  "Weekly quota": "Weekly",
}

const SMALL_WORDS = new Set(["a", "an", "and", "as", "at", "by", "for", "in", "of", "on", "or", "the", "to", "vs"])

/** "Total usage" → "Total Usage"; model ids and words with digits stay as written. */
export function displayMetricLabel(label: string): string {
  const alias = LABEL_ALIASES[label]
  if (alias) return alias
  return label
    .split(" ")
    .map((word, index) => {
      if (!/^[a-z][a-z'-]*$/.test(word)) return word
      if (index > 0 && SMALL_WORDS.has(word)) return word
      return word.charAt(0).toUpperCase() + word.slice(1)
    })
    .join(" ")
}

const SPEND_ROW_LABELS = new Set(["Today", "Yesterday", "Last 7 Days", "Last 30 Days", "This Week", "This Month"])

/**
 * Providers whose spend rows stay above the fold, as on macOS: Freebuff keeps every row visible,
 * Muse's spend rows are its only usage rows, and Hermes's period token rows are the card's core.
 */
const SPEND_ROWS_ALWAYS_VISIBLE = new Set(["freebuff", "hermes", "muse"])

/**
 * The local spend tiles macOS draws side by side as one strip (`WidgetDescriptor.spendTiles`).
 * OpenRouter and Hermes report period rows of their own, which stay plain rows there.
 */
const SPEND_TILE_LABELS = new Set(["Today", "Yesterday", "Last 7 Days", "Last 30 Days"])
const PERIOD_ROWS_NOT_TILES = new Set(["hermes", "openrouter"])

const ON_DEMAND_BY_PROVIDER: Record<string, string[]> = {
  antigravity: ["Argon Weekly", "Session — Claude and GPT Models", "Weekly — Claude and GPT Models"],
  claude: ["Sonnet", "Claude Design", "Rate Limit Resets"],
  codex: ["Spark", "Spark Weekly", "Reviews", "Credits", "Rate Limit Resets"],
  cursor: ["Grok Bot usage", "On-demand", "Requests", "Credits"],
  copilot: ["Chat", "Completions"],
  devin: ["Extra usage balance"],
  grok: ["Pay as you go"],
  // Hermes keeps its period token rows above the fold; the trend chart sits below the caret.
  hermes: ["Usage Trend"],
  openrouter: ["Key Limit"],
  zai: ["Web Searches"],
}

/**
 * Subscription quota meters stay Always Visible; token and spend history (Today, Yesterday,
 * Last 30 Days, and provider-specific optional rows) sits On Demand, mirroring macOS
 * `DefaultLayout.expandedMetricIDs`.
 */
export function isDefaultOnDemand(baseProviderId: string, lineLabel: string): boolean {
  if (SPEND_ROW_LABELS.has(lineLabel)) return !SPEND_ROWS_ALWAYS_VISIBLE.has(baseProviderId)
  return ON_DEMAND_BY_PROVIDER[baseProviderId]?.includes(lineLabel) ?? false
}

/** Whether a row is one of the provider's local spend tiles, which share one strip on the card. */
export function isSpendTile(baseProviderId: string, lineLabel: string): boolean {
  return SPEND_TILE_LABELS.has(lineLabel) && !PERIOD_ROWS_NOT_TILES.has(baseProviderId)
}

/** The micro label over a spend-strip cell; macOS titles the rolling windows "7 Days" / "30 Days". */
export function spendTileTitle(label: string): string {
  return label.startsWith("Last ") ? label.slice("Last ".length) : label
}

/** A user override (from Customize) wins over the provider default. */
export function isMetricOnDemand(
  metricIdValue: string,
  baseProviderId: string,
  lineLabel: string,
  overrides: Record<string, boolean>,
): boolean {
  const override = overrides[metricIdValue]
  if (typeof override === "boolean") return override
  return isDefaultOnDemand(baseProviderId, lineLabel)
}
