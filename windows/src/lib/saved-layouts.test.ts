import { beforeEach, expect, it, vi } from "vitest"
import { applySavedLayout, listSavedLayouts, removeSavedLayout, reviewSavedLayout, saveCurrentLayout } from "@/lib/saved-layouts"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

const native = vi.hoisted(() => ({
  library: undefined as unknown,
  writes: vi.fn(),
}))
vi.mock("@tauri-apps/api/core", () => ({ isTauri: () => true, invoke: native.writes }))
vi.mock("@tauri-apps/plugin-store", () => ({
  LazyStore: class { async get() { return structuredClone(native.library) } },
}))

beforeEach(() => {
  native.library = undefined
  native.writes.mockReset().mockImplementation(async (_name, { changes }) => {
    const library = changes.find((change: { key: string }) => change.key === "savedLayouts.v1")
    if (library) native.library = structuredClone(library.value)
  })
  useAppPluginStore.setState({ pluginSettings: { order: ["retired", "custom:one", "claude"], disabled: [], trayLines: { "custom:one": ["Weekly"] } } })
  useAppPreferencesStore.setState({ modernDensity: "compact", showAccountIdentity: false })
  useModernLayoutStore.setState({ hydrated: true, initialized: true, pinnedMetricIds: ["custom:one::Weekly"] })
})

it("restores a custom card and previous layout in one write without re-registering a missing provider", async () => {
  const id = (await saveCurrentLayout("Work")).entries[0].id
  await expect(saveCurrentLayout(" work ")).rejects.toThrow("already uses")
  expect(JSON.stringify(native.library)).not.toContain("showAccountIdentity")

  useAppPluginStore.setState({ pluginSettings: { order: ["claude", "custom:one", "added"], disabled: ["custom:one"] } })
  useAppPreferencesStore.setState({ modernDensity: "regular", showAccountIdentity: true })
  useModernLayoutStore.setState({ pinnedMetricIds: [] })
  const review = await reviewSavedLayout(id)
  expect(review).toMatchObject({ providers: 2, skipped: 1 })
  expect(useAppPreferencesStore.getState().modernDensity).toBe("regular")
  native.writes.mockClear()
  await applySavedLayout(review)
  expect(native.writes).toHaveBeenCalledOnce()
  expect(useAppPluginStore.getState().pluginSettings).toMatchObject({
    order: ["custom:one", "claude", "added"], disabled: [], trayLines: { "custom:one": ["Weekly"] },
  })
  expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual(["custom:one::Weekly"])
  expect(useAppPreferencesStore.getState()).toMatchObject({ modernDensity: "compact", showAccountIdentity: true })
  await applySavedLayout(await reviewSavedLayout(null))
  expect(useAppPluginStore.getState().pluginSettings?.order).toEqual(["claude", "custom:one", "added"])
  expect(useAppPreferencesStore.getState().modernDensity).toBe("regular")
  await removeSavedLayout(id)
  expect((await listSavedLayouts()).entries).toEqual([])
})

it("keeps the current layout and previous recovery point if the save fails", async () => {
  const id = (await saveCurrentLayout("Work")).entries[0].id
  useAppPreferencesStore.setState({ modernDensity: "regular" })
  const original = useAppPluginStore.getState().pluginSettings
  native.writes.mockRejectedValueOnce(new Error("Disk unavailable"))
  await expect(applySavedLayout(await reviewSavedLayout(id))).rejects.toThrow("Disk unavailable")
  expect(useAppPluginStore.getState().pluginSettings).toBe(original)
  expect(useAppPreferencesStore.getState().modernDensity).toBe("regular")
  expect((await listSavedLayouts()).previous).toBeUndefined()
})
