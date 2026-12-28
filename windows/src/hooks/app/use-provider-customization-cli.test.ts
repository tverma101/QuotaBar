import { beforeEach, describe, expect, it, vi } from "vitest"
import { applyDesktopSettings, applyProviderCustomization } from "./use-provider-customization-cli"
import { EMPTY_MODERN_LAYOUT } from "@/lib/modern-layout"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { loadTokenSpeedModelLimit, saveTokenSpeedModelLimit } from "@/lib/settings"
import { useGenerationSpeedStore } from "@/stores/generation-speed-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

vi.mock("@/lib/settings", async importOriginal => ({
  ...await importOriginal<typeof import("@/lib/settings")>(),
  loadTokenSpeedModelLimit: vi.fn().mockResolvedValue(3),
  saveTokenSpeedModelLimit: vi.fn().mockResolvedValue(undefined),
  saveModernLayout: vi.fn().mockResolvedValue(undefined),
}))

describe("provider customization from the CLI", () => {
  beforeEach(() => {
    useAppPluginStore.setState({
      pluginsMeta: [
        { id: "muse", name: "Muse Code", lines: [{ type: "text", label: "Last 30 Days", scope: "overview" }], primaryCandidates: [], iconUrl: null, iconFilePath: "", brandColor: null },
        { id: "freebuff", name: "Freebuff", lines: [{ type: "progress", label: "Weekly", scope: "overview" }], primaryCandidates: [], iconUrl: null, iconFilePath: "", brandColor: null },
      ],
      pluginSettings: { order: ["muse", "freebuff"], disabled: ["muse"] },
    })
    useModernLayoutStore.getState().setFromPersisted({ ...EMPTY_MODERN_LAYOUT, initialized: true })
  })
  const apply = vi.fn(async changes => {
    const state = useAppPluginStore.getState()
    state.setPluginSettings({ ...state.pluginSettings!, ...changes })
  })

  it("lists disabled providers and applies the same metric and tray settings", async () => {
    expect(await applyProviderCustomization({ action: "list" }, apply)).toMatchObject([
      { id: "muse", enabled: false }, { id: "freebuff", enabled: true },
    ])
    await applyProviderCustomization({ action: "enable", id: "muse" }, apply)
    await applyProviderCustomization({ action: "menu-bar", id: "muse", value: "hide" }, apply)
    await applyProviderCustomization({ action: "metric", id: "muse::Last 30 Days", value: "hide" }, apply)
    expect(await applyProviderCustomization({ action: "show", id: "muse" }, apply)).toMatchObject([
      { enabled: true, menuBarVisible: false, metrics: [{ id: "muse::Last 30 Days", visible: false }] },
    ])
    await expect(applyProviderCustomization({ action: "metric", id: "muse::Last 30 Days", value: "pin" }, apply))
      .rejects.toThrow("cannot be pinned")
    expect(await applyProviderCustomization({ action: "metric", id: "freebuff::Weekly", value: "pin" }, apply))
      .toMatchObject([{ metrics: [{ pinned: true }] }])
  })
})

it("reports and applies supported desktop settings through the existing settings store", async () => {
  vi.mocked(loadTokenSpeedModelLimit).mockResolvedValue(3)
  vi.mocked(saveTokenSpeedModelLimit).mockResolvedValue(undefined)
  expect(await applyDesktopSettings({ action: "settings-list" })).toEqual([
    { id: "token-speed-model-limit", title: "Token Speed Model Limit", value: "3", choices: ["3", "4", "5", "10", "20"] },
  ])
  vi.mocked(loadTokenSpeedModelLimit).mockResolvedValueOnce(4)
  await expect(applyDesktopSettings({ action: "settings-get", id: "token-speed-model-limit" }))
    .resolves.toMatchObject([{ value: "4" }])
  await expect(applyDesktopSettings({ action: "settings-set", id: "token-speed-model-limit", value: "5" }))
    .resolves.toMatchObject([{ value: "5" }])
  expect(saveTokenSpeedModelLimit).toHaveBeenCalledExactlyOnceWith(5)
  expect(useGenerationSpeedStore.getState().modelLimit).toBe(5)
  await expect(applyDesktopSettings({ action: "settings-set", id: "token-speed-model-limit", value: "0" }))
    .rejects.toThrow("Choose 3, 4, 5, 10 or 20")
  expect(saveTokenSpeedModelLimit).toHaveBeenCalledTimes(1)
  vi.mocked(saveTokenSpeedModelLimit).mockRejectedValueOnce(new Error("disk full"))
  await expect(applyDesktopSettings({ action: "settings-set", id: "token-speed-model-limit", value: "10" }))
    .rejects.toThrow("disk full")
  expect(useGenerationSpeedStore.getState().modelLimit).toBe(5)
})
