import { act, renderHook } from "@testing-library/react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import type { UpdateStatus } from "@/hooks/use-app-update"

const { isVisible, claimAutoUpdate, clearLaunchHiddenOnce, loadAlwaysUpdate } = vi.hoisted(() => ({
  isVisible: vi.fn(), claimAutoUpdate: vi.fn(), clearLaunchHiddenOnce: vi.fn(async () => {}), loadAlwaysUpdate: vi.fn(),
}))
vi.mock("@tauri-apps/api/core", () => ({ isTauri: () => true }))
vi.mock("@tauri-apps/api/window", () => ({ getCurrentWindow: () => ({ isVisible }) }))
vi.mock("@/lib/settings", () => ({ claimAutoUpdate, clearLaunchHiddenOnce, loadAlwaysUpdate, saveAlwaysUpdate: vi.fn() }))

import { useAlwaysUpdate } from "@/hooks/use-always-update"
import { useAlwaysUpdateStore } from "@/stores/always-update-store"

const ready: UpdateStatus = { status: "ready", version: "1.2.0" }

async function start(status: UpdateStatus = ready) {
  const install = vi.fn()
  const view = renderHook((current: UpdateStatus) => useAlwaysUpdate(current, install), { initialProps: status })
  await act(() => vi.advanceTimersByTimeAsync(0))
  return { install, view }
}

describe("useAlwaysUpdate", () => {
  beforeEach(() => {
    vi.useFakeTimers()
    useAlwaysUpdateStore.setState({ alwaysUpdate: null })
    loadAlwaysUpdate.mockReset().mockResolvedValue(true)
    claimAutoUpdate.mockReset().mockResolvedValue(true)
    isVisible.mockReset().mockResolvedValue(false)
  })
  afterEach(() => vi.useRealTimers())

  it("installs a ready update once while the window is closed", async () => {
    const { install } = await start()
    await act(() => vi.advanceTimersByTimeAsync(180_000))
    expect(claimAutoUpdate).toHaveBeenCalledWith("1.2.0")
    expect(install).toHaveBeenCalledTimes(1)
  })

  it("waits for an open window to close", async () => {
    isVisible.mockResolvedValue(true)
    const { install } = await start()
    await act(() => vi.advanceTimersByTimeAsync(120_000))
    expect(install).not.toHaveBeenCalled()
    isVisible.mockResolvedValue(false)
    await act(() => vi.advanceTimersByTimeAsync(60_000))
    expect(install).toHaveBeenCalledTimes(1)
  })

  it("does nothing unless the user chose it", async () => {
    loadAlwaysUpdate.mockResolvedValue(false)
    const { install } = await start()
    expect(install).not.toHaveBeenCalled()
  })

  it("forgets the hidden launch when its install fails", async () => {
    const { install, view } = await start()
    expect(install).toHaveBeenCalledTimes(1)
    view.rerender({ status: "error", message: "Install failed" })
    expect(clearLaunchHiddenOnce).toHaveBeenCalledTimes(1)
  })

  it("does not repeat a version that was already tried", async () => {
    claimAutoUpdate.mockResolvedValue(false)
    const { install } = await start()
    await act(() => vi.advanceTimersByTimeAsync(180_000))
    expect(install).not.toHaveBeenCalled()
    expect(claimAutoUpdate).toHaveBeenCalledTimes(1)
  })
})
