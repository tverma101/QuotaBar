import { act, renderHook } from "@testing-library/react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"

const { getEnabledPluginIdsMock, listenMock } = vi.hoisted(() => ({
  getEnabledPluginIdsMock: vi.fn(),
  listenMock: vi.fn(),
}))

vi.mock("@/lib/settings", () => ({
  getEnabledPluginIds: getEnabledPluginIdsMock,
}))

vi.mock("@tauri-apps/api/event", () => ({ listen: listenMock }))

import { useProbeAutoUpdate } from "@/hooks/app/use-probe-auto-update"

type HookProps = Parameters<typeof useProbeAutoUpdate>[0]

describe("useProbeAutoUpdate", () => {
  beforeEach(() => {
    listenMock.mockReset().mockResolvedValue(vi.fn())
    getEnabledPluginIdsMock.mockReset()
    getEnabledPluginIdsMock.mockImplementation((settings: { order: string[]; disabled: string[] }) =>
      settings.order.filter((id) => !settings.disabled.includes(id))
    )
  })

  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it.each([
    ["Usage request failed. Check your connection.", 1],
    ["Not logged in.", 0],
  ])("retries %s when the network returns", async (error, retries) => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 10, 20, 12))
    const startBatch = vi.fn().mockResolvedValue(undefined)
    renderHook(() => useProbeAutoUpdate({
      pluginSettings: { order: ["codex", "claude"], disabled: [] },
      autoUpdateInterval: 15,
      setLoadingForPlugins: vi.fn(),
      setErrorForPlugins: vi.fn(),
      isPluginLoading: () => false,
      getPluginError: (id) => (id === "codex" ? error : null),
      startBatch,
    }))

    await act(async () => {
      window.dispatchEvent(new Event("online"))
      await vi.advanceTimersByTimeAsync(3_000)
    })
    expect(startBatch).toHaveBeenCalledTimes(retries)
    if (retries) expect(startBatch).toHaveBeenCalledWith(["codex"])

    // A dead connection must not be retried until the next scheduled refresh.
    await act(async () => { await vi.advanceTimersByTimeAsync(10 * 60_000) })
    expect(startBatch).toHaveBeenCalledTimes(retries ? 4 : 0)
  })

  it("preserves the quota deadline when only settings fields change at +14 minutes", async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 10, 20, 12))
    const startBatch = vi.fn().mockResolvedValue(undefined)
    const { result, rerender } = renderHook(
      (props: HookProps) => useProbeAutoUpdate(props),
      {
        initialProps: {
          pluginSettings: { order: ["codex"], disabled: [] },
          autoUpdateInterval: 15,
          setLoadingForPlugins: vi.fn(),
          setErrorForPlugins: vi.fn(),
          isPluginLoading: vi.fn(() => false),
          getPluginError: () => null,
          startBatch,
        },
      }
    )

    await act(async () => {
      await vi.advanceTimersByTimeAsync(14 * 60_000)
    })
    rerender({
      pluginSettings: { order: ["codex"], disabled: [], trayLines: { codex: ["Used"] } },
      autoUpdateInterval: 15,
      setLoadingForPlugins: vi.fn(),
      setErrorForPlugins: vi.fn(),
      isPluginLoading: vi.fn(() => false),
      getPluginError: () => null,
      startBatch,
    })

    expect(result.current.autoUpdateNextAt).toBe(new Date(2026, 10, 20, 12, 15).getTime())
    await act(async () => {
      await vi.advanceTimersByTimeAsync(60_000)
    })
    expect(startBatch).toHaveBeenCalledExactlyOnceWith(["codex"])
  })

  it("re-bases the deadline when the interval changes", async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 10, 20, 12))
    const startBatch = vi.fn().mockResolvedValue(undefined)
    const baseProps: Omit<HookProps, "autoUpdateInterval"> = {
      pluginSettings: { order: ["codex"], disabled: [] },
      setLoadingForPlugins: vi.fn(),
      setErrorForPlugins: vi.fn(),
      isPluginLoading: vi.fn(() => false),
      getPluginError: () => null,
      startBatch,
    }
    const { result, rerender } = renderHook((props: HookProps) => useProbeAutoUpdate(props), {
      initialProps: { ...baseProps, autoUpdateInterval: 15 },
    })

    await act(async () => {
      await vi.advanceTimersByTimeAsync(14 * 60_000)
    })
    rerender({ ...baseProps, autoUpdateInterval: 30 })

    expect(result.current.autoUpdateNextAt).toBe(new Date(2026, 10, 20, 12, 44).getTime())
    await act(async () => {
      await vi.advanceTimersByTimeAsync(29 * 60_000)
    })
    expect(startBatch).not.toHaveBeenCalled()
    await act(async () => {
      await vi.advanceTimersByTimeAsync(60_000)
    })
    expect(startBatch).toHaveBeenCalledExactlyOnceWith(["codex"])
  })

  it("re-bases the deadline when the enabled set changes", async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 10, 20, 12))
    const startBatch = vi.fn().mockResolvedValue(undefined)
    const { result, rerender } = renderHook((props: HookProps) => useProbeAutoUpdate(props), {
      initialProps: {
        pluginSettings: { order: ["codex"], disabled: [] },
        autoUpdateInterval: 15,
        setLoadingForPlugins: vi.fn(),
        setErrorForPlugins: vi.fn(),
        isPluginLoading: vi.fn(() => false),
        getPluginError: () => null,
        startBatch,
      },
    })

    await act(async () => {
      await vi.advanceTimersByTimeAsync(14 * 60_000)
    })
    rerender({
      pluginSettings: { order: ["claude"], disabled: [] },
      autoUpdateInterval: 15,
      setLoadingForPlugins: vi.fn(),
      setErrorForPlugins: vi.fn(),
      isPluginLoading: vi.fn(() => false),
      getPluginError: () => null,
      startBatch,
    })

    expect(result.current.autoUpdateNextAt).toBe(new Date(2026, 10, 20, 12, 29).getTime())
    await act(async () => {
      await vi.advanceTimersByTimeAsync(15 * 60_000)
    })
    expect(startBatch).toHaveBeenCalledExactlyOnceWith(["claude"])
  })

  it("re-bases the timer on a manual schedule reset", async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 10, 20, 12))
    const startBatch = vi.fn().mockResolvedValue(undefined)
    const { result } = renderHook(() =>
      useProbeAutoUpdate({
        pluginSettings: { order: ["codex"], disabled: [] },
        autoUpdateInterval: 15,
        setLoadingForPlugins: vi.fn(),
        setErrorForPlugins: vi.fn(),
        isPluginLoading: vi.fn(() => false),
        getPluginError: () => null,
        startBatch,
      })
    )

    await act(async () => {
      await vi.advanceTimersByTimeAsync(14 * 60_000)
    })
    act(() => {
      result.current.resetAutoUpdateSchedule()
    })
    expect(result.current.autoUpdateNextAt).toBe(new Date(2026, 10, 20, 12, 29).getTime())

    await act(async () => {
      await vi.advanceTimersByTimeAsync(60_000)
    })
    expect(startBatch).not.toHaveBeenCalled()
    await act(async () => {
      await vi.advanceTimersByTimeAsync(14 * 60_000)
    })
    expect(startBatch).toHaveBeenCalledExactlyOnceWith(["codex"])
  })

  it("handles native resume without waiting for focus and does not run twice", () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 10, 20, 12))
    const startBatch = vi.fn().mockResolvedValue(undefined)
    renderHook(() =>
      useProbeAutoUpdate({
        pluginSettings: { order: ["codex"], disabled: [] },
        autoUpdateInterval: 15,
        setLoadingForPlugins: vi.fn(),
        setErrorForPlugins: vi.fn(),
        isPluginLoading: vi.fn(() => false),
        getPluginError: () => null,
        startBatch,
      })
    )

    const [event, resume] = listenMock.mock.lastCall!
    expect(event).toBe("refresh:power-resume")
    act(() => {
      vi.setSystemTime(new Date(2026, 10, 20, 12, 40))
      resume()
    })
    expect(startBatch).toHaveBeenCalledExactlyOnceWith(["codex"])
    act(() => window.dispatchEvent(new Event("focus")))
    expect(startBatch).toHaveBeenCalledTimes(1)
  })

  it("catches up once when the wall clock moves past multiple deadlines during sleep", () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 10, 20, 12))
    const startBatch = vi.fn().mockResolvedValue(undefined)
    const { result } = renderHook(() =>
      useProbeAutoUpdate({
        pluginSettings: { order: ["codex", "disabled"], disabled: ["disabled"] },
        autoUpdateInterval: 15,
        setLoadingForPlugins: vi.fn(),
        setErrorForPlugins: vi.fn(),
        isPluginLoading: vi.fn(() => false),
        getPluginError: () => null,
        startBatch,
      })
    )

    const resumedAt = new Date(2026, 10, 22, 12).getTime()
    act(() => {
      vi.setSystemTime(resumedAt)
      window.dispatchEvent(new Event("focus"))
      document.dispatchEvent(new Event("visibilitychange"))
    })

    expect(startBatch).toHaveBeenCalledExactlyOnceWith(["codex"])
    expect(result.current.autoUpdateNextAt).toBe(resumedAt + 15 * 60_000)
  })

  it("refreshes at local midnight without postponing the metering deadline", async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 10, 20, 23, 58))
    const startBatch = vi.fn().mockResolvedValue(undefined)
    const { result } = renderHook(() =>
      useProbeAutoUpdate({
        pluginSettings: { order: ["codex"], disabled: [] },
        autoUpdateInterval: 15,
        setLoadingForPlugins: vi.fn(),
        setErrorForPlugins: vi.fn(),
        isPluginLoading: vi.fn(() => false),
        getPluginError: () => null,
        startBatch,
      })
    )

    await act(async () => {
      await vi.advanceTimersByTimeAsync(2 * 60_000)
    })
    expect(startBatch).toHaveBeenCalledExactlyOnceWith(["codex"])
    expect(result.current.autoUpdateNextAt).toBe(new Date(2026, 10, 21, 0, 13).getTime())

    await act(async () => {
      await vi.advanceTimersByTimeAsync(13 * 60_000)
    })
    expect(startBatch).toHaveBeenCalledTimes(2)
  })

  it("keeps auto-update cleared when plugin settings are missing", () => {
    const { result } = renderHook(() =>
      useProbeAutoUpdate({
        pluginSettings: null,
        autoUpdateInterval: 15,
        setLoadingForPlugins: vi.fn(),
        setErrorForPlugins: vi.fn(),
        isPluginLoading: vi.fn(() => false),
        getPluginError: () => null,
        startBatch: vi.fn(),
      })
    )

    act(() => {
      result.current.resetAutoUpdateSchedule()
    })

    expect(result.current.autoUpdateNextAt).toBeNull()
  })

  it("resets the schedule when enabled plugins are present", () => {
    const nowSpy = vi.spyOn(Date, "now").mockReturnValue(10_000)

    const { result } = renderHook(() =>
      useProbeAutoUpdate({
        pluginSettings: { order: ["codex"], disabled: [] },
        autoUpdateInterval: 15,
        setLoadingForPlugins: vi.fn(),
        setErrorForPlugins: vi.fn(),
        isPluginLoading: vi.fn(() => false),
        getPluginError: () => null,
        startBatch: vi.fn(),
      })
    )

    act(() => {
      result.current.resetAutoUpdateSchedule()
    })

    expect(result.current.autoUpdateNextAt).toBe(910_000)
    nowSpy.mockRestore()
  })

  it("skips providers that are still loading when auto-update fires", async () => {
    vi.useFakeTimers()
    vi.setSystemTime(10_000)

    const setLoadingForPlugins = vi.fn()
    const setErrorForPlugins = vi.fn()
    const startBatch = vi.fn().mockResolvedValue(["idle"])
    const isPluginLoading = vi.fn((id: string) => id === "slow")

    renderHook(() =>
      useProbeAutoUpdate({
        pluginSettings: { order: ["slow", "idle"], disabled: [] },
        autoUpdateInterval: 15,
        setLoadingForPlugins,
        setErrorForPlugins,
        isPluginLoading,
        getPluginError: () => null,
        startBatch,
      })
    )

    await act(async () => {
      await vi.advanceTimersByTimeAsync(15 * 60_000)
    })

    expect(isPluginLoading).toHaveBeenCalledWith("slow")
    expect(isPluginLoading).toHaveBeenCalledWith("idle")
    expect(setLoadingForPlugins).toHaveBeenCalledWith(["idle"])
    expect(startBatch).toHaveBeenCalledWith(["idle"])
    expect(setErrorForPlugins).not.toHaveBeenCalled()
  })

  it("does not start an auto-update batch when every provider is still loading", async () => {
    vi.useFakeTimers()
    vi.setSystemTime(10_000)

    const setLoadingForPlugins = vi.fn()
    const setErrorForPlugins = vi.fn()
    const startBatch = vi.fn()

    const { result } = renderHook(() =>
      useProbeAutoUpdate({
        pluginSettings: { order: ["slow"], disabled: [] },
        autoUpdateInterval: 15,
        setLoadingForPlugins,
        setErrorForPlugins,
        isPluginLoading: vi.fn(() => true),
        getPluginError: () => null,
        startBatch,
      })
    )

    expect(result.current.autoUpdateNextAt).toBe(910_000)

    await act(async () => {
      await vi.advanceTimersByTimeAsync(15 * 60_000)
    })

    expect(result.current.autoUpdateNextAt).toBe(1_810_000)
    expect(setLoadingForPlugins).not.toHaveBeenCalled()
    expect(startBatch).not.toHaveBeenCalled()
    expect(setErrorForPlugins).not.toHaveBeenCalled()
  })
})
