import { act, renderHook } from "@testing-library/react"
import { beforeEach, describe, expect, it, vi } from "vitest"
import { useProbe } from "@/hooks/app/use-probe"
import type { PluginSettings } from "@/lib/settings"
import { useAppPluginStore } from "@/stores/app-plugin-store"

const { invokeMock, listenMock } = vi.hoisted(() => ({
  invokeMock: vi.fn(),
  listenMock: vi.fn(),
}))

vi.mock("@tauri-apps/api/core", () => ({
  invoke: invokeMock,
}))

vi.mock("@tauri-apps/api/event", () => ({
  listen: listenMock,
}))

describe("useProbe", () => {
  beforeEach(() => {
    invokeMock.mockReset()
    listenMock.mockReset()
    listenMock.mockResolvedValue(vi.fn())
    useAppPluginStore.setState({ pluginSettings: null, pluginsMeta: [] })
    invokeMock.mockImplementation(async (_cmd: string, args: any) => ({
      batchId: args.batchId,
      pluginIds: args.probeTargets?.map((target: { instanceId: string }) => target.instanceId) ?? args.pluginIds ?? [],
    }))
  })

  it("rechecks enabled providers when a scheduled batch waits for event listeners", async () => {
    vi.useFakeTimers()
    try {
      vi.setSystemTime(new Date(2026, 11, 29, 12))
      let releaseListener!: (unlisten: () => void) => void
      listenMock.mockImplementationOnce(() => new Promise((resolve) => { releaseListener = resolve }))
      const enabled: PluginSettings = { order: ["claude", "codex"], disabled: [] }
      useAppPluginStore.getState().setPluginSettings(enabled)
      const { result, unmount } = renderHook(() => useProbe({
        pluginSettings: enabled,
        autoUpdateInterval: 15,
      }))
      await act(async () => { await vi.advanceTimersByTimeAsync(15 * 60_000) })
      expect(invokeMock).not.toHaveBeenCalled()
      useAppPluginStore.getState().setPluginSettings({ ...enabled, disabled: ["codex"] })
      await act(async () => {
        releaseListener(vi.fn())
        await vi.advanceTimersByTimeAsync(0)
      })
      expect(invokeMock).toHaveBeenCalledOnce()
      expect(invokeMock).toHaveBeenCalledWith("start_probe_batch", expect.objectContaining({
        pluginIds: ["claude"],
        probeTargets: [{ instanceId: "claude", baseProviderId: "claude", label: undefined }],
      }))
      expect(result.current.pluginStates.codex.loading).toBe(false)
      expect(result.current.pluginStates.codex.error).toBeNull()
      unmount()
    } finally {
      vi.useRealTimers()
    }
  })

  it("attributes a mixed automatic dispatch rejection only to admitted providers", async () => {
    vi.useFakeTimers()
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    try {
      vi.setSystemTime(new Date(2026, 11, 29, 12))
      let releaseListener!: (unlisten: () => void) => void
      listenMock.mockImplementationOnce(() => new Promise(resolve => { releaseListener = resolve }))
      invokeMock.mockRejectedValueOnce(new Error("batch unavailable"))
      const enabled: PluginSettings = { order: ["claude", "codex"], disabled: [] }
      useAppPluginStore.getState().setPluginSettings(enabled)
      const { result, unmount } = renderHook(() => useProbe({
        pluginSettings: enabled,
        autoUpdateInterval: 15,
      }))
      await act(async () => { await vi.advanceTimersByTimeAsync(15 * 60_000) })
      useAppPluginStore.getState().setPluginSettings({ ...enabled, disabled: ["codex"] })
      await act(async () => {
        releaseListener(vi.fn())
        await vi.advanceTimersByTimeAsync(0)
      })
      expect(result.current.pluginStates.claude).toMatchObject({ loading: false, error: "Failed to start probe" })
      expect(result.current.pluginStates.codex).toMatchObject({ loading: false, error: null })
      expect(errorSpy).toHaveBeenCalledWith("Failed to start auto-update batch:", expect.any(Error))
      unmount()
    } finally {
      errorSpy.mockRestore()
      vi.useRealTimers()
    }
  })

  it("does not clear a direct credential-save request while older automatic work is skipped and fails", async () => {
    vi.useFakeTimers()
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    try {
      vi.setSystemTime(new Date(2026, 11, 29, 12))
      let releaseListener!: (unlisten: () => void) => void
      listenMock.mockImplementationOnce(() => new Promise(resolve => { releaseListener = resolve }))
      invokeMock.mockRejectedValueOnce(new Error("automatic unavailable"))
      const enabled: PluginSettings = { order: ["claude", "codex"], disabled: [] }
      useAppPluginStore.getState().setPluginSettings(enabled)
      const { result, unmount } = renderHook(() => useProbe({
        pluginSettings: enabled,
        autoUpdateInterval: 15,
      }))
      await act(async () => { await vi.advanceTimersByTimeAsync(15 * 60_000) })
      useAppPluginStore.getState().setPluginSettings({ ...enabled, disabled: ["codex"] })
      let explicit!: Promise<string[] | undefined>
      act(() => {
        // Same entry point as App.handleUpdateProviderAccountCredentials:
        // loading + direct startBatch, without a manual cooldown marker.
        result.current.setLoadingForPlugins(["codex"])
        explicit = result.current.startBatch(["codex"])
      })
      await act(async () => {
        releaseListener(vi.fn())
        await explicit
        await vi.advanceTimersByTimeAsync(0)
      })
      expect(invokeMock).toHaveBeenCalledTimes(2)
      expect(invokeMock).toHaveBeenNthCalledWith(1, "start_probe_batch", expect.objectContaining({ pluginIds: ["claude"] }))
      expect(invokeMock).toHaveBeenNthCalledWith(2, "start_probe_batch", expect.objectContaining({ pluginIds: ["codex"] }))
      expect(result.current.pluginStates.claude).toMatchObject({ loading: false, error: "Failed to start probe" })
      expect(result.current.pluginStates.codex).toMatchObject({ loading: true, error: null })
      unmount()
    } finally {
      errorSpy.mockRestore()
      vi.useRealTimers()
    }
  })

  it("never falls back to all-provider IPC when every automatic target is disabled", async () => {
    let releaseListener!: (unlisten: () => void) => void
    listenMock.mockImplementationOnce(() => new Promise((resolve) => { releaseListener = resolve }))
    const initial: PluginSettings = { order: ["codex"], disabled: [] }
    useAppPluginStore.getState().setPluginSettings(initial)
    const { result } = renderHook(() => useProbe({
      pluginSettings: initial,
      autoUpdateInterval: 15,
    }))
    let pending!: Promise<string[] | undefined>
    act(() => {
      result.current.setLoadingForPlugins(["codex"])
      pending = result.current.startAutomaticBatch(["codex"], true)
    })
    useAppPluginStore.getState().setPluginSettings({ ...initial, disabled: ["codex"] })
    await act(async () => {
      releaseListener(vi.fn())
      expect(await pending).toEqual([])
    })
    expect(invokeMock).not.toHaveBeenCalled()
    expect(result.current.pluginStates.codex).toMatchObject({ loading: false, error: null })
  })

  it("preserves an explicit manual probe of a disabled provider", async () => {
    const disabled: PluginSettings = { order: ["codex"], disabled: ["codex"] }
    useAppPluginStore.getState().setPluginSettings(disabled)
    const { result } = renderHook(() => useProbe({
      pluginSettings: disabled,
      autoUpdateInterval: 15,
    }))
    await act(async () => { await result.current.startBatch(["codex"]) })
    expect(invokeMock).toHaveBeenCalledWith("start_probe_batch", expect.objectContaining({
      pluginIds: ["codex"],
      probeTargets: [{ instanceId: "codex", baseProviderId: "codex", label: undefined }],
    }))
  })

  it("keeps startBatch stable while resolving latest provider account settings", async () => {
    const initialSettings: PluginSettings = {
      order: ["cursor"],
      disabled: [],
      providerInstances: {},
      trayLines: {},
    }
    const accountSettings: PluginSettings = {
      order: ["cursor:work"],
      disabled: [],
      providerInstances: {
        "cursor:work": { baseProviderId: "cursor", label: "Work" },
      },
      trayLines: {},
    }

    const { result, rerender } = renderHook(
      ({ pluginSettings }) =>
        useProbe({
          pluginSettings,
          autoUpdateInterval: 15,
        }),
      { initialProps: { pluginSettings: initialSettings } }
    )

    const firstStartBatch = result.current.startBatch
    rerender({ pluginSettings: accountSettings })

    expect(result.current.startBatch).toBe(firstStartBatch)

    await act(async () => {
      await result.current.startBatch(["cursor:work"])
    })

    expect(invokeMock).toHaveBeenCalledWith(
      "start_probe_batch",
      expect.objectContaining({
        pluginIds: ["cursor:work"],
        probeTargets: [
          {
            instanceId: "cursor:work",
            baseProviderId: "cursor",
            label: "Work",
          },
        ],
      })
    )
  })

  it("uses zustand store for probe targets before React rerenders", async () => {
    const initialSettings: PluginSettings = {
      order: ["cursor"],
      disabled: [],
      providerInstances: {},
      trayLines: {},
    }
    const accountSettings: PluginSettings = {
      order: ["cursor", "cursor:work"],
      disabled: [],
      providerInstances: {
        "cursor:work": { baseProviderId: "cursor", label: "Work" },
      },
      trayLines: {},
    }

    const { result } = renderHook(() =>
      useProbe({
        pluginSettings: initialSettings,
        autoUpdateInterval: 15,
      })
    )

    useAppPluginStore.getState().setPluginSettings(accountSettings)

    await act(async () => {
      await result.current.startBatch(["cursor:work"])
    })

    expect(invokeMock).toHaveBeenCalledWith(
      "start_probe_batch",
      expect.objectContaining({
        probeTargets: [
          {
            instanceId: "cursor:work",
            baseProviderId: "cursor",
            label: "Work",
          },
        ],
      })
    )
  })
})
