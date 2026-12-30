(function () {
  function dayKey(date) {
    return [date.getFullYear(), date.getMonth() + 1, date.getDate()]
      .map(value => String(value).padStart(2, "0")).join("-")
  }

  function label(tokens) {
    for (const [unit, scale] of [["B", 1e9], ["M", 1e6], ["K", 1e3]]) {
      if (tokens >= scale) return Number((tokens / scale).toFixed(1)) + unit + " tokens"
    }
    return tokens + " tokens"
  }

  function probe(ctx) {
    const account = ctx.account
    if (account && account.instanceId !== account.baseProviderId) {
      throw "Extra Muse Code accounts need a separate Muse Code login. QuotaBar reads only this PC's local Muse Code history."
    }
    const daily = JSON.parse(ctx.host.muse.history())
    if (!Array.isArray(daily)) throw "Muse Code history could not be read."
    const now = new Date(ctx.nowIso || Date.now())
    const day = offset => dayKey(new Date(now.getFullYear(), now.getMonth(), now.getDate() + offset))
    const rows = daily.filter(row => row.date >= day(-29) && row.date <= day(0))
    if (daily.length) {
      ctx.host.usageDaily.ingest({ displayName: "Muse Code", daily: daily.map(row => ({
        date: row.date, totalTokens: row.totalTokens, totalCost: null,
      })) })
    }
    const lines = []
    for (const [title, group] of [
      ["Today", rows.filter(row => row.date === day(0))],
      ["Yesterday", rows.filter(row => row.date === day(-1))],
      ["Last 30 Days", rows],
    ]) {
      const total = group.reduce((sum, row) => sum + row.totalTokens, 0)
      if (!total) continue
      const models = new Map()
      for (const row of group) for (const [model, tokens] of Object.entries(row.models)) {
        models.set(model, (models.get(model) || 0) + tokens)
      }
      const modelBreakdown = Array.from(models, ([model, tokens]) => ({ model, tokens, percent: tokens / total * 100 }))
        .sort((a, b) => b.tokens - a.tokens || a.model.localeCompare(b.model))
      lines.push(ctx.line.text({ label: title, value: label(total), modelBreakdown }))
    }
    if (rows.length) lines.push(ctx.line.barChart({ label: "Usage Trend", points: rows.map(row => ({
      label: `${Number(row.date.slice(5, 7))}/${Number(row.date.slice(8))}`,
      value: row.totalTokens, valueLabel: label(row.totalTokens),
    })), note: "From local Muse Code sessions" }))
    return { lines }
  }

  globalThis.__openusage_plugin = { id: "muse", probe }
})()
