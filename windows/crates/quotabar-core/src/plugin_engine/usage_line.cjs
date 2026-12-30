// The desktop embeds this file in QuickJS. Plugin tests run the same builder.
// A day can have fewer attributed tokens than its full measured total.
module.exports = function usageLine({ label, daily, formatTokens = String, modelTokenCount, tokensOnly = false }) {
  let tokens = 0
  let costNanos = 0
  let priced = false
  let incomplete = false
  const models = new Map()

  function price(row) {
    if (tokensOnly) return null
    for (const raw of [row.totalCost, row.costUsd, row.costUSD]) {
      if (raw == null || raw === "") continue
      const amount = Number(raw)
      if (Number.isFinite(amount) && amount >= 0) return Math.round(amount * 1e9)
    }
    return null
  }

  for (const day of daily) {
    if (!day) continue
    const count = Number(day.totalTokens)
    if (!Number.isSafeInteger(count) || count < 0) continue
    tokens += count
    const cost = price(day)
    if (cost !== null) {
      costNanos += cost
      priced = true
    }
    if (day.costIncomplete || (count > 0 && cost === null)) incomplete = true
    for (const [model, entry] of Object.entries(day.models ?? {})) {
      if (!entry || !model.trim()) continue
      const amount = modelTokenCount ? modelTokenCount(entry) : Number(entry.totalTokens)
      if (!Number.isSafeInteger(amount) || amount <= 0) continue
      const row = models.get(model) ?? { model, tokens: 0 }
      row.tokens += amount
      const modelCost = price(entry)
      if (modelCost !== null) row.costUsd = ((row.costUsd ?? 0) * 1e9 + modelCost) / 1e9
      if (entry.costIncomplete || modelCost === null) row.costIncomplete = true
      models.set(model, row)
    }
  }

  const usage = { tokens, costUsd: priced || (!tokens && !tokensOnly) ? costNanos / 1e9 : null }
  const line = { type: "text", label, usage }
  const rows = Array.from(models.values()).sort((a, b) => b.tokens - a.tokens || a.model.localeCompare(b.model))
  const attributed = rows.reduce((sum, row) => sum + row.tokens, 0)
  if (attributed > 0 && attributed <= tokens) {
    for (const row of rows) row.percent = Math.round(row.tokens / tokens * 1000) / 10
    if (rows.some(row => row.costIncomplete)) incomplete = true
    line.modelBreakdown = rows
  }
  if (incomplete) usage.costIncomplete = true
  const dollars = usage.costUsd === null ? "" : (incomplete ? "≥$" : "$") + usage.costUsd.toFixed(2) + " · "
  line.value = dollars + formatTokens(tokens) + " tokens"
  return line
}
