import { expect, it } from "vitest"
import { SpeedCurve, SpeedPlot, smoothPath, speedAxisTicks } from "@/lib/generation-speed-curve"

const DAY = 86_400_000
const start = new Date(2026, 6, 6).getTime()
const week = (replies: [number, number][]) =>
  new SpeedCurve(replies.map(([day, speed]) => ({ finishedMs: start + day * DAY, speed, seconds: 100 / speed, weight: 1 })), start, start + 7 * DAY)

it("reads each moment from nearby replies and leaves quiet stretches empty", () => {
  const curve = week([[0.5, 10], [0.5, 30], [5, 80]])
  expect(curve.samples).toHaveLength(57)
  expect(curve.samples[4]!.speed).toBe(20)
  expect(curve.samples[20]).toMatchObject({ speed: null, responseTime: null })
  const plot = new SpeedPlot(curve, "speed", 30, 300)
  expect(plot.runs).toHaveLength(2)
  expect(plot.indexAt(-50)).toBe(0)
  expect(plot.indexAt(999)).toBe(56)
})

it("names the shortest reply as fastest when reply time leads", () => {
  const curve = week([[1, 10], [5, 80]])
  const speed = curve.extremes("speed")!
  expect(curve.samples[speed.fastest]!.speed).toBe(80)
  expect(curve.extremes("responseTime")).toEqual(speed)
  expect(week([]).extremes("speed")).toBeNull()
})

it("ignores a lone odd reply in a busy period", () => {
  const steady = Array.from({ length: 40 }, (_, i): [number, number] => [1 + i * 0.01, 50])
  const curve = week([...steady, [5, 900]])
  expect(Math.max(...curve.samples.map((s) => s.speed ?? 0))).toBe(50)
})

it("labels a week by weekday, a day by hour and a month by date", () => {
  const ticks = speedAxisTicks(week([[0.5, 10]]), "en-US")
  expect(ticks.map((t) => t.label).join("")).toBe("MTWTFSS")
  expect(ticks.map((t) => t.hasReplies)).toEqual([true, false, false, false, false, false, false])
  expect(speedAxisTicks(new SpeedCurve([], start, start + DAY), "en-US")[1]!.label).toMatch(/^5\sAM$/)
  expect(speedAxisTicks(new SpeedCurve([], start, start + 30 * DAY), "en-US").map((t) => t.label)[1]).toBe("7/12")
})

it("draws a smooth path that never overshoots a peak", () => {
  const path = smoothPath([{ x: 0, y: 50 }, { x: 10, y: 20 }, { x: 20, y: 50 }])
  const ys = path.match(/-?[\d.]+ (-?[\d.]+)/g)!.map((pair) => Number(pair.split(" ")[1]))
  expect(Math.min(...ys)).toBe(20)
  expect(Math.max(...ys)).toBe(50)
})
