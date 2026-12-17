import { renderHook } from "@testing-library/react"
import { beforeEach, describe, expect, it, vi } from "vitest"
import { useSettingsSystemActions } from "./use-settings-system-actions"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

const native = vi.hoisted(() => ({ invoke: vi.fn() }))
const settings = vi.hoisted(() => ({ save: vi.fn() }))
vi.mock("@tauri-apps/api/core", () => ({ invoke: native.invoke, isTauri: () => true }))
vi.mock("@/lib/settings", async (original) => ({
  ...await original<typeof import("@/lib/settings")>(),
  saveGlobalShortcut: settings.save,
}))

const old = "CommandOrControl+Shift+U"
const next = "Control+Shift+O"

function setup() {
  const setGlobalShortcut = vi.fn()
  const { result } = renderHook(() => useSettingsSystemActions({
    pluginSettings: null,
    setAutoUpdateInterval: vi.fn(),
    setAutoUpdateNextAt: vi.fn(),
    setGlobalShortcut,
    setStartHidden: vi.fn(),
    setStartOnLogin: vi.fn(),
    applyStartOnLogin: vi.fn().mockResolvedValue(undefined),
  }))
  return { change: result.current.handleGlobalShortcutChange, setGlobalShortcut }
}

describe("saving a global shortcut", () => {
  beforeEach(() => {
    vi.resetAllMocks()
    useAppPreferencesStore.setState({ globalShortcut: old })
    native.invoke.mockResolvedValue(undefined)
    settings.save.mockResolvedValue(undefined)
  })

  it("registers once and saves only after native success", async () => {
    const { change, setGlobalShortcut } = setup()
    await change(next)
    expect(native.invoke).toHaveBeenCalledExactlyOnceWith("update_global_shortcut", { shortcut: next })
    expect(settings.save).toHaveBeenCalledExactlyOnceWith(next)
    expect(setGlobalShortcut).toHaveBeenCalledExactlyOnceWith(next)
    expect(native.invoke.mock.invocationCallOrder[0]).toBeLessThan(settings.save.mock.invocationCallOrder[0])
  })

  it("does not replace the UI or persisted value if native registration fails", async () => {
    const { change, setGlobalShortcut } = setup()
    native.invoke.mockRejectedValueOnce(new Error("Shortcut unavailable"))
    await expect(change(next)).rejects.toThrow("Shortcut unavailable")
    expect(settings.save).not.toHaveBeenCalled()
    expect(setGlobalShortcut).not.toHaveBeenCalled()
  })

  it("restores native registration if saving the preference fails", async () => {
    const { change, setGlobalShortcut } = setup()
    settings.save.mockRejectedValueOnce(new Error("Could not save"))
    await expect(change(next)).rejects.toThrow("Could not save")
    expect(native.invoke).toHaveBeenLastCalledWith("update_global_shortcut", { shortcut: old })
    expect(setGlobalShortcut).not.toHaveBeenCalled()
  })
})
