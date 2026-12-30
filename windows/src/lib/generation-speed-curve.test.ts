import { expect, it } from "vitest"
import { SpeedCurve, SpeedPlot, smoothPath, speedAxisTicks, typicalSpeed, type SpeedReply } from "@/lib/generation-speed-curve"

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

it("weighted quickselect typicalSpeed matches sorting across duplicate, skewed, and sorted distributions", () => {
  const reference = (replies: SpeedReply[]): number | null => {
    const sorted = [...replies].sort((a, b) => a.speed - b.speed)
    const half = sorted.reduce((sum, reply) => sum + reply.weight, 0) / 2
    let covered = 0
    for (const [index, { speed, weight }] of sorted.entries()) {
      covered += weight
      if (covered > half) return speed
      if (covered === half) return (speed + (sorted[index + 1]?.speed ?? speed)) / 2
    }
    return null
  }

  let seed = 0x12345678
  const nextInt = (max: number) => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
    return seed % max
  }

  const sizes = [0, 1, 2, 3, 24, 25, 26, 40, 64, 128, 257]
  for (let trial = 0; trial < 120; trial += 1) {
    const count = sizes[trial % sizes.length]!
    const replies: SpeedReply[] = []
    for (let i = 0; i < count; i += 1) {
      let speed: number
      if (trial % 4 === 0) speed = nextInt(200) + 1
      else if (trial % 4 === 1) speed = (nextInt(5) + 1) * 10
      else if (trial % 4 === 2) speed = i + 1
      else speed = count - i
      const weight = trial % 3 === 0 ? 1 : nextInt(500) + 1
      replies.push({ finishedMs: start + i * 60_000, speed, seconds: 4, weight })
    }
    expect(typicalSpeed(replies)).toBe(reference(replies))
  }
})
