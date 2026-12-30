import { isTauri } from "@tauri-apps/api/core"
import { writeImage } from "@tauri-apps/plugin-clipboard-manager"
import { formatSpendAmount, type SpendAmount, type SpendRow } from "@/lib/spend-rows"
import { TOTAL_SPEND_METRIC_TITLE, otherMetric, type TotalSpendMetric } from "@/lib/total-spend"
import type { TokenTimelineBucket } from "@/lib/history-token-timeline"

type ShareBar = { fraction: number; color: string }
export type ShareRow = { label: string; value: string; detail?: string; bar?: ShareBar }
export type UsageShareCard = {
  title: string
  subtitle?: string
  rows: ShareRow[]
  chart?: ShareBar[][]
}

export function spendShareCard({
  title, period, totals, rows, focus, nameFor, chart, estimated,
}: {
  title: string
  period: string
  totals: Record<TotalSpendMetric, SpendAmount>
  rows: SpendRow[]
  focus: TotalSpendMetric
  nameFor: (row: SpendRow) => string
  chart?: ShareBar[][]
  estimated?: boolean
}): UsageShareCard {
  const companion = otherMetric(focus)
  const value = (row: Record<TotalSpendMetric, SpendAmount>, metric: TotalSpendMetric) =>
    formatSpendAmount(row[metric], metric)
  const total = totals[focus]?.value ?? 0
  return {
    title,
    subtitle: estimated ? `${period} · Estimated costs included` : period,
    chart,
    rows: [
      { label: TOTAL_SPEND_METRIC_TITLE[focus], value: value(totals, focus) },
      { label: TOTAL_SPEND_METRIC_TITLE[companion], value: value(totals, companion) },
      ...rows.map((row) => ({
        label: nameFor(row),
        value: `${value(row, focus)}  /  ${value(row, companion)}`,
        bar: total > 0 && row[focus] ? { fraction: row[focus].value / total, color: row.color } : undefined,
      })),
    ],
  }
}

export function historyShareChart(
  buckets: TokenTimelineBucket[], focus: TotalSpendMetric, colors: Map<string, string>,
): ShareBar[][] {
  const count = Math.min(buckets.length, 96)
  const columns = Array.from({ length: count }, () => new Map<string, number>())
  buckets.forEach((bucket, index) => {
    const column = columns[Math.floor(index * count / buckets.length)]
    const values = focus === "cost" ? bucket.costValues : bucket.values
    for (const [id, value] of values) column.set(id, (column.get(id) ?? 0) + value)
  })
  const peak = Math.max(0, ...columns.map((column) => [...column.values()].reduce((sum, value) => sum + value, 0)))
  if (peak === 0) return []
  return columns.map((column) => [...colors].flatMap(([id, color]) => {
    const value = column.get(id)
    return value ? [{ fraction: value / peak, color }] : []
  }))
}

/** Rasterize the displayed usage values offscreen without capturing any of the app or desktop. */
export function renderUsageShareCard(card: UsageShareCard, dark: boolean): HTMLCanvasElement {
  const width = 440
  const padding = 24
  const contentWidth = width - 2 * padding
  const chartHeight = card.chart?.length ? 78 : 0
  const rowHeight = (row: ShareRow) => 29 + (row.detail ? 17 : 0) + (row.bar ? 9 : 0)
  const maxRows = 60
  const rows = card.rows.length > maxRows
    ? [...card.rows.slice(0, maxRows), { label: "More Metrics", value: `+${card.rows.length - maxRows}` }]
    : card.rows
  const height = 116 + (card.subtitle ? 23 : 0) + chartHeight + rows.reduce((sum, row) => sum + rowHeight(row), 0)
  const scale = 2
  const canvas = document.createElement("canvas")
  canvas.width = width * scale
  canvas.height = height * scale
  const ctx = canvas.getContext("2d")
  if (!ctx) throw new Error("Couldn’t create the usage card image.")
  ctx.scale(scale, scale)
  const palette = dark
    ? { bg: "#171719", ink: "#f5f5f7", muted: "#b1b2bd", rule: "#34343a" }
    : { bg: "#fafafa", ink: "#1b1b20", muted: "#575b65", rule: "#e3e4e8" }
  ctx.fillStyle = palette.bg
  ctx.fillRect(0, 0, width, height)

  function text(value: string, x: number, y: number, maxWidth: number, font: string, color: string) {
    if (!ctx) return
    ctx.font = font
    ctx.fillStyle = color
    let label = value.replace(/[\u0000-\u001f\u007f]/g, " ").slice(0, 180)
    if (ctx.measureText(label).width > maxWidth) {
      const chars = [...label]
      while (chars.length > 0 && ctx.measureText(`${chars.join("")}…`).width > maxWidth) chars.pop()
      label = `${chars.join("")}…`
    }
    ctx.fillText(label, x, y)
  }

  text("QuotaBar", padding, 31, contentWidth, "700 14px system-ui", palette.muted)
  text(card.title, padding, 65, contentWidth, "700 26px system-ui", palette.ink)
  let y = 87
  if (card.subtitle) {
    text(card.subtitle, padding, y, contentWidth, "13px system-ui", palette.muted)
    y += 23
  }
  if (card.chart?.length) {
    const gap = 1
    const size = contentWidth / card.chart.length
    card.chart.forEach((column, index) => {
      let bottom = y + 59
      for (const part of column) {
        const barHeight = 59 * Math.max(0, Math.min(1, part.fraction))
        bottom -= barHeight
        ctx.fillStyle = part.color
        ctx.fillRect(padding + index * size, bottom, size - gap, barHeight)
      }
    })
    y += chartHeight
  }
  for (const row of rows) {
    ctx.fillStyle = palette.rule
    ctx.fillRect(padding, y - 5, contentWidth, 1)
    ctx.textAlign = "left"
    text(row.label, padding, y + 14, 194, "600 14px system-ui", palette.ink)
    ctx.textAlign = "right"
    text(row.value, width - padding, y + 14, 183, "600 14px system-ui", palette.ink)
    ctx.textAlign = "left"
    if (row.detail) text(row.detail, padding, y + 33, contentWidth, "12px system-ui", palette.muted)
    if (row.bar) {
      const top = y + rowHeight(row) - 15
      ctx.fillStyle = palette.rule
      ctx.fillRect(padding, top, contentWidth, 4)
      ctx.fillStyle = row.bar.color
      ctx.fillRect(padding, top, contentWidth * Math.min(1, Math.max(0, row.bar.fraction)), 4)
    }
    y += rowHeight(row)
  }
  return canvas
}

export async function copyUsageShareCard(card: UsageShareCard, dark: boolean): Promise<void> {
  const canvas = renderUsageShareCard(card, dark)
  const png = await new Promise<Blob>((resolve, reject) => {
    canvas.toBlob((blob) => blob ? resolve(blob) : reject(new Error("Couldn’t encode the usage card.")), "image/png")
  })
  if (isTauri()) await writeImage(await png.arrayBuffer())
  else await navigator.clipboard.write([new ClipboardItem({ "image/png": png })])
}
