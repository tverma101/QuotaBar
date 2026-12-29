// Run from windows/ with bun scripts/benchmark-reports.ts. Synthetic local data only.
import { deepStrictEqual } from "node:assert"
import { analyzeSpeed, type SpeedReading } from "../src/lib/generation-speed"
import { buildTokenTimeline, indexTokenTimeline, selectedUsageRows, timelineDayKey, tokenTimelineFromIndex, type TokenTimelineRange } from "../src/lib/history-token-timeline"
import { summarizeUsageHistory } from "../src/lib/usage-history-summary"
import type { UsageDailyRow } from "../src/lib/usage-daily"

const now = new Date(2026, 11, 28, 20)
const ranges: TokenTimelineRange[] = ["30 Days", "90 Days", "All Time", "90 Days", "30 Days", "All Time"]
const rows: UsageDailyRow[] = []
for (let day = 0; day < 1800; day++) {
  const dayKey = timelineDayKey(new Date(2026, 11, 28 - day))
  for (let source = 0; source < 26; source++) {
    const family = source % 2 ? "claude" : "codex"
    rows.push({
      instanceId: `${family}:fixture-${source}`, dayKey, displayName: family,
      totalTokens: 10_000 + day * source, costUsd: (day + source) % 7 ? (source + 1) / 4 : null,
      inputTokens: null, outputTokens: null, source: "local_logs", ingestedAtMs: day,
      models: [{name: `route/model-${source % 6}`, totalTokens: 10_000 + day * source,
                costUsd: (day + source) % 7 ? (source + 1) / 4 : null }],
    })
  }
}
const reading: SpeedReading = { issue: null, points: [], pointModels: Array.from({ length: 24 }, (_, i) => `fixture/model-${i}`) }
for (let i = 0; i < 96_000; i++) {
  const ms = now.getTime() - i * 7481
  const duration = 1500 + (i * 1459) % 70_000
  reading.points.push([ms, duration, 40 + (i * 47) % 2200, i % reading.pointModels.length, duration])
}

function historyWork(reuseIndex: boolean) {
  const index = reuseIndex ? indexTokenTimeline(rows, now) : null
  return ranges.map(range => index ? tokenTimelineFromIndex(index, range) : buildTokenTimeline(rows, now, range))
}

// Both paths include one chart index and the identical model/account fold. Only
// the retrieval of rows for each selected day differs.
function detailWork(indexed: boolean) {
  const index = indexTokenTimeline(rows, now)
  const timeline = tokenTimelineFromIndex(index, "30 Days")
  return timeline.buckets.map(bucket => {
    const day = timelineDayKey(bucket.date)
    const selected = indexed ? selectedUsageRows(index, "30 Days", bucket)
      : rows.filter(row => row.dayKey === day)
    return summarizeUsageHistory(selected, now).providers
  })
}

function speedWork(eager: boolean) {
  const result = analyzeSpeed(reading, "30 Days", now)
  const models = eager ? result.models : result.models.slice(0, 1)
  const plotted = models.map(model => model.curve.samples)
  return { samples: result.samples, firstCurve: plotted[0] }
}

function median(operation: () => unknown) {
  operation()
  const measurements = Array.from({ length: 9 }, () => {
    const start = performance.now()
    operation()
    return performance.now() - start
  }).sort((a, b) => a - b)
  return measurements[4]!
}

deepStrictEqual(historyWork(false), historyWork(true))
deepStrictEqual(speedWork(true), speedWork(false))
deepStrictEqual(detailWork(false), detailWork(true))
const cases = [
  { workflow: "History, 6 range selections", inputs: rows.length, before: median(() => historyWork(false)), after: median(() => historyWork(true)) },
  { workflow: "History, 30 day-by-model selections", inputs: rows.length, before: median(() => detailWork(false)), after: median(() => detailWork(true)) },
  { workflow: "Token Speed, first selected model", inputs: reading.points.length, before: median(() => speedWork(true)), after: median(() => speedWork(false)) },
]
console.table(cases.map(({ workflow, inputs, before, after }) => ({
  workflow, inputs, beforeMs: before.toFixed(1), afterMs: after.toFixed(1), improvement: `${(before / after).toFixed(2)}x`,
})))
