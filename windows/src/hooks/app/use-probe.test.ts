import { act, renderHook } from "@testing-library/react"
import { beforeEach, describe, expect, it, vi } from "vitest"
import { useProbe } from "@/hooks/app/use-probe"
import type { PluginSettings } from "@/lib/settings"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { probeStartFailedIds } from "@/lib/probe-start-error"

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

  it("preserves a completed explicit account result when an older mixed automatic start rejects", async () => {
    vi.useFakeTimers()
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    try {
      vi.setSystemTime(new Date(2026, 11, 29, 12))
      const handlers = new Map<string, (event: { payload: unknown }) => void>()
      listenMock.mockImplementation(async (name: string, handler: (event: { payload: unknown }) => void) => {
        handlers.set(name, handler)
        return vi.fn()
      })
      let rejectAutomatic!: (error: Error) => void
      invokeMock.mockImplementationOnce(() => new Promise((_resolve, reject) => {
        rejectAutomatic = reject
      }))
      const settings: PluginSettings = { order: ["claude", "codex"], disabled: [] }
      useAppPluginStore.getState().setPluginSettings(settings)
      const { result, unmount } = renderHook(() => useProbe({
        pluginSettings: settings,
        autoUpdateInterval: 15,
      }))
      await act(async () => { await vi.advanceTimersByTimeAsync(15 * 60_000) })
      expect(invokeMock).toHaveBeenNthCalledWith(1, "start_probe_batch", expect.objectContaining({
        pluginIds: ["claude", "codex"],
      }))
      await act(async () => {
        result.current.setLoadingForPlugins(["codex"])
        await result.current.startBatch(["codex"])
      })
      expect(invokeMock).toHaveBeenNthCalledWith(2, "start_probe_batch", expect.objectContaining({
        pluginIds: ["codex"],
      }))
      const explicitId = invokeMock.mock.calls[1][1].batchId
      const output = { providerId: "codex", displayName: "Codex", iconUrl: "icon-codex", lines: [] }
      act(() => {
        handlers.get("probe:result")!({ payload: { batchId: explicitId, output } })
        handlers.get("probe:batch-complete")!({ payload: { batchId: explicitId } })
      })
      const valid = result.current.pluginStates.codex
      expect(valid).toMatchObject({ data: output, loading: false, error: null })
      await act(async () => {
        rejectAutomatic(new Error("delayed automatic failure"))
        await vi.advanceTimersByTimeAsync(0)
      })
      expect(result.current.pluginStates.claude).toMatchObject({ loading: false, error: "Failed to start probe" })
      expect(result.current.pluginStates.codex).toEqual(valid)
      expect(errorSpy).toHaveBeenCalledWith("Failed to start auto-update batch:", expect.any(Error))
      unmount()
    } finally {
      errorSpy.mockRestore()
      vi.useRealTimers()
    }
  })

  it("shows a later automatic failure when an older coalesced explicit completion was missed", async () => {
    vi.useFakeTimers()
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    try {
      vi.setSystemTime(new Date(2026, 11, 29, 12))
      const handlers = new Map<string, (event: { payload: unknown }) => void>()
      listenMock.mockImplementation(async (name: string, handler: (event: { payload: unknown }) => void) => {
        handlers.set(name, handler)
        return vi.fn()
      })
      const settings: PluginSettings = { order: ["codex"], disabled: [] }
      useAppPluginStore.getState().setPluginSettings(settings)
      const { result, unmount } = renderHook(() => useProbe({
        pluginSettings: settings,
        autoUpdateInterval: 15,
      }))
      for (let index = 0; index < 2; index++) {
        await act(async () => {
          result.current.setLoadingForPlugins(["codex"])
          await result.current.startBatch(["codex"])
        })
      }
      const newestId = invokeMock.mock.calls[1][1].batchId
      const output = { providerId: "codex", displayName: "Codex", iconUrl: "icon-codex", lines: [] }
      act(() => {
        // Native coalescing publishes the latest batch ID only. Completion
        // for the first explicit batch was lost, but the result is valid.
        handlers.get("probe:result")!({ payload: { batchId: newestId, output } })
        handlers.get("probe:batch-complete")!({ payload: { batchId: newestId } })
      })
      expect(result.current.pluginStates.codex).toMatchObject({ data: output, loading: false, error: null })
      invokeMock.mockRejectedValueOnce(new Error("later automatic failure"))
      await act(async () => { await vi.advanceTimersByTimeAsync(15 * 60_000) })
      expect(invokeMock).toHaveBeenCalledTimes(3)
      expect(result.current.pluginStates.codex).toMatchObject({
        data: output, loading: false, error: "Failed to start probe",
      })
      unmount()
    } finally {
      errorSpy.mockRestore()
      vi.useRealTimers()
    }
  })

  it("does not let an older result or automatic rejection release newer explicit ownership", async () => {
    vi.useFakeTimers()
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    try {
      vi.setSystemTime(new Date(2026, 11, 29, 12))
      const handlers = new Map<string, (event: { payload: unknown }) => void>()
      listenMock.mockImplementation(async (name: string, handler: (event: { payload: unknown }) => void) => {
        handlers.set(name, handler)
        return vi.fn()
      })
      let rejectAutomatic!: (error: Error) => void
      invokeMock.mockImplementationOnce(() => new Promise((_resolve, reject) => { rejectAutomatic = reject }))
      const settings: PluginSettings = { order: ["claude", "codex"], disabled: [] }
      useAppPluginStore.getState().setPluginSettings(settings)
      const { result, unmount } = renderHook(() => useProbe({
        pluginSettings: settings,
        autoUpdateInterval: 15,
      }))
      await act(async () => { await vi.advanceTimersByTimeAsync(15 * 60_000) })
      for (let index = 0; index < 2; index++) {
        await act(async () => {
          result.current.setLoadingForPlugins(["codex"])
          await result.current.startBatch(["codex"])
        })
      }
      const ids = invokeMock.mock.calls.slice(1).map(([, args]) => args.batchId)
      const olderOutput = { providerId: "codex", displayName: "Older Codex", iconUrl: "icon-codex", lines: [] }
      act(() => {
        handlers.get("probe:result")!({ payload: { batchId: ids[0], output: olderOutput } })
        handlers.get("probe:batch-complete")!({ payload: { batchId: ids[0] } })
      })
      // Result processing has existing loading semantics; the old automatic
      // failure must not change whatever the valid provider result produced.
      const valid = result.current.pluginStates.codex
      expect(valid.error).toBeNull()
      await act(async () => {
        rejectAutomatic(new Error("older automatic failure"))
        await vi.advanceTimersByTimeAsync(0)
      })
      expect(result.current.pluginStates.codex).toEqual(valid)
      expect(result.current.pluginStates.claude.error).toBe("Failed to start probe")
      const newerOutput = { ...olderOutput, displayName: "Newest Codex" }
      act(() => {
        handlers.get("probe:result")!({ payload: { batchId: ids[1], output: newerOutput } })
        handlers.get("probe:batch-complete")!({ payload: { batchId: ids[1] } })
      })
      expect(result.current.pluginStates.codex).toMatchObject({ data: newerOutput, loading: false, error: null })
      unmount()
    } finally {
      errorSpy.mockRestore()
      vi.useRealTimers()
    }
  })

  it("attributes overlapping automatic failures to their own loading request", async () => {
    const rejects: ((error: Error) => void)[] = []
    invokeMock.mockImplementation(() => new Promise((_resolve, reject) => { rejects.push(reject) }))
    const settings: PluginSettings = { order: ["codex"], disabled: [] }
    useAppPluginStore.getState().setPluginSettings(settings)
    const { result } = renderHook(() => useProbe({ pluginSettings: settings, autoUpdateInterval: 15 }))
    const requests: Promise<unknown>[] = []
    for (let index = 0; index < 2; index++) {
      await act(async () => {
        result.current.setLoadingForPlugins(["codex"])
        // Same sequence as startup/enablement followed by caller error attribution.
        requests.push(result.current.startAutomaticBatch(["codex"]).catch(error =>
          result.current.setErrorForPlugins(probeStartFailedIds(error, ["codex"]), "Failed to start probe")
        ))
        await Promise.resolve()
      })
    }
    expect(rejects).toHaveLength(2)
    await act(async () => { rejects[0](new Error("older failed")); await requests[0] })
    expect(result.current.pluginStates.codex).toMatchObject({ loading: true, error: null })
    await act(async () => { rejects[1](new Error("newer failed")); await requests[1] })
    expect(result.current.pluginStates.codex).toMatchObject({ loading: false, error: "Failed to start probe" })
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
