import { describe, expect, it } from "vitest"
import {
  analyzeSpeed, customSpeedPeriod, formatReading, parseSpeedPeriod, shownModel, speedScanWindow, speedSourceFor, speedUnit, type SpeedReading,
} from "@/lib/generation-speed"

const NOW = new Date(2026, 6, 15, 15, 0)
const at = (daysAgo: number, hour = 12) => new Date(2026, 6, 15 - daysAgo, hour).getTime()
type Point = SpeedReading["points"][number]
/** A reply timed only as a whole. */
const whole = (points: [number, number, number, number][]) =>
  points.map((point): Point => [...point, point[1]])
const reading = (points: Point[], pointModels: string[], extra: Partial<SpeedReading> = {}): SpeedReading =>
  ({ issue: null, points, pointModels, ...extra })

describe("analyzeSpeed", () => {
  it("keeps distinct routes readable without changing identity or timing", () => {
    const ids = ["a/flash", "b/flash", "vendor/slow"]
    const source = reading(whole([[at(0), 1000, 80, 0], [at(0), 2000, 80, 1], [at(0), 4000, 80, 2]]), ids)
    const models = analyzeSpeed(source, "Today", NOW).models
    expect(models.map(model => [model.id, model.name, model.speed])).toEqual([
      ["a/flash", "a/flash", 80], ["b/flash", "b/flash", 40], ["vendor/slow", "slow", 20],
    ])
  })

  it("applies catalog display names without altering raw model IDs or timing", () => {
    const legacy = "deepseek/deepseek-v4-flash"
    const source = reading(whole([[at(0), 2000, 160, 0], [at(0), 1000, 50, 1]]), [legacy, ""], {
      modelDisplayNames: { [legacy]: "DeepSeek V4.1 Flash" },
    })
    const models = analyzeSpeed(source, "Today", NOW).models
    expect(models.map(model => [model.id, model.name, model.speed])).toEqual([
      [legacy, "DeepSeek V4.1 Flash", 80], ["", "Unattributed", 50],
    ])
  })

  it("measures each model on its own, most used first with unnamed replies last", () => {
    const result = analyzeSpeed(reading(whole([
      [at(0), 1000, 100, 0], [at(0), 1000, 100, 0], [at(0), 1000, 100, 0], [at(0), 1000, 100, 0],
      [at(0), 1000, 40, 1], [at(0), 1000, 50, 1], [at(0), 1000, 900, 1],
      [at(0), 4000, 80, 2], [at(0), 2000, 40, 2],
    ]), ["", "openrouter/fast", "\tasked"]), "Today", NOW)
    expect(result.samples).toBe(9)
    expect(result.models.map((m) => [m.name, m.requested, m.samples])).toEqual([
      ["fast", false, 3], ["asked", true, 2], ["Unattributed", false, 4],
    ])
    // Three replies use the median, so one odd reply can't lead; two use the average.
    expect(result.models[0]!.speed).toBe(50)
    expect(result.models[1]).toMatchObject({ speed: 20, responseTime: 3 })
  })

  it("keeps each period to its own calendar days", () => {
    const source = reading(whole([[at(0), 1000, 10, 0], [at(6, 0), 1000, 10, 0], [at(7, 23), 1000, 10, 0], [at(29, 0), 1000, 10, 0]]), ["m"])
    expect(analyzeSpeed(source, "Today", NOW).samples).toBe(1)
    expect(analyzeSpeed(source, "7 Days", NOW).samples).toBe(2)
    expect(analyzeSpeed(source, "30 Days", NOW).samples).toBe(4)
    expect(speedScanWindow(NOW).historyMs).toBe(at(29, 0))
  })

  it("excludes today's replies from Yesterday and extends custom ranges to the scan boundary", () => {
    const source = reading(whole([[at(0, 0), 1000, 10, 0], [at(1, 0), 1000, 20, 0], [at(44, 0), 1000, 30, 0], [at(45), 1000, 100, 0]]), ["m"])
    expect(analyzeSpeed(source, "Yesterday", NOW).models[0]?.speed).toBe(20)
    expect(analyzeSpeed(source, "45 Days", NOW).samples).toBe(3)
    expect(speedScanWindow(NOW, 45).historyMs).toBe(at(44, 0))
    expect(parseSpeedPeriod("90 Days")).toBe("90 Days")
    expect(parseSpeedPeriod("91 Days")).toBeNull()
    expect(customSpeedPeriod(1.5)).toBeNull()
  })

  it("compares only today, and only with enough replies yesterday", () => {
    const day = (daysAgo: number, tokens: number, count: number, model = 0) =>
      Array.from({ length: count }, (): [number, number, number, number] => [at(daysAgo), 1000, tokens, model])
    const source = reading(whole([...day(0, 120, 1), ...day(1, 100, 3), ...day(0, 5, 1, 1), ...day(1, 5, 2, 1)]), ["a", "b"])
    const today = analyzeSpeed(source, "Today", NOW).models
    expect(today.find((m) => m.id === "a")!.change).toBeCloseTo(0.2)
    expect(today.find((m) => m.id === "b")!.change).toBeNull()
    expect(analyzeSpeed(source, "7 Days", NOW).models[0]!.change).toBeNull()
  })

  it("leads with writing speed where the wait was estimated, counting replies by their output", () => {
    const writing = { m: { tokensPerSecond: 200, startSeconds: 2, calls: 90 } }
    // Three short replies that were mostly waiting, and one long one.
    const source = reading([
      [at(0), 2500, 20, 0, 400], [at(0), 2500, 20, 0, 400], [at(0), 2500, 20, 0, 400], [at(0), 7000, 1000, 0, 5000],
      [at(0), 2000, 100, 1, 2000],
      ...Array.from({ length: 3 }, (): Point => [at(1), 4000, 200, 0, 2000]),
    ], ["m", "few"], { writing })
    const [model, few] = analyzeSpeed(source, "Today", NOW).models
    expect(model).toMatchObject({ estimated: true, speed: 200, responseTime: 3.625 })
    expect(model!.change).toBeCloseTo(1060 / 6.2 / 100 - 1)
    expect(few).toMatchObject({ estimated: false, speed: 50 })
    expect(speedUnit("claude", model!)).toBe("tok/s est.")
    expect(speedUnit("claude", few!)).toBe("tok/s incl. wait")
    expect(speedUnit("codex", few!)).toBe("tok/s")
  })

  it("falls back to the most used model when the picked one has no replies", () => {
    const { models } = analyzeSpeed(reading(whole([[at(0), 1000, 1, 0], [at(0), 1000, 1, 0], [at(0), 1000, 1, 1]]), ["a", "b"]), "Today", NOW)
    expect(shownModel(models, "b")!.id).toBe("b")
    expect(shownModel(models, "gone")!.id).toBe("a")
    expect(shownModel([], "a")).toBeNull()
  })
})

it("formats speeds and reply times", () => {
  expect([0.05, 42.34, 134.4].map((v) => formatReading(v, "speed"))).toEqual(["<0.1", "42.3", "134"])
  expect([4.26, 75].map((v) => formatReading(v, "responseTime"))).toEqual(["4.3s", "1m 15s"])
  expect(formatReading(null, "speed")).toBe("—")
})

it("maps provider cards to the tool that records their timing", () => {
  expect(["antigravity-ide", "zai", "opencode-go", "opencode", "devin", "factory", "cursor", "constructor"].map(speedSourceFor))
    .toEqual(["antigravity", "zcode", "opencode", "opencode", "devin", "factory", "cursor", null])
})
