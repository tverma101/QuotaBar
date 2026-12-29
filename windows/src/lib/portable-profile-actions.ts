import { invoke } from "@tauri-apps/api/core"
import { buildMetricDescriptors } from "@/lib/metric-registry"
import { runPluginSettingsOperation } from "@/lib/plugin-settings-operation"
import {
  exportProfilePreferences, parseProfile, previewProfilePreferences,
  PROFILE_SCHEMA, type PortableProfile,
} from "@/lib/portable-profile"
import { exportProfileLayout, previewProfileLayout } from "@/lib/portable-profile-layout"
import { saveProfileSettings } from "@/lib/settings"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

const filters = [{ name: "QuotaBar JSON Profile", extensions: ["json"] }]

function currentLayout() {
  const { pluginSettings: plugins, pluginsMeta } = useAppPluginStore.getState()
  const layout = useModernLayoutStore.getState()
  if (!plugins || !layout.hydrated) throw new Error("QuotaBar is opening. Try again in a moment.")
  const descriptors = buildMetricDescriptors(pluginsMeta, { ...plugins, disabled: [] })
  return { plugins, layout, descriptors }
}

function prepareProfile(profile: PortableProfile) {
  const { plugins, layout, descriptors } = currentLayout()
  const settings = previewProfilePreferences(profile, useAppPreferencesStore.getState(), useUsagePresentationStore.getState())
  const providerLayout = previewProfileLayout(profile.providers ?? [], plugins, layout, descriptors)
  const preview = {
    profile,
    settings: settings.supported,
    providers: providerLayout.bindings.length,
    metrics: providerLayout.metrics,
    skipped: settings.skipped + providerLayout.skipped,
    bindings: providerLayout.bindings,
  }
  return { preview, settings, providerLayout }
}

export type ProfilePreview = ReturnType<typeof prepareProfile>["preview"]

export async function chooseProfile(): Promise<ProfilePreview | null> {
  try {
    const text = await invoke<string | null>("read_portable_profile")
    return text === null ? null : prepareProfile(parseProfile(text.replace(/^\uFEFF/, ""))).preview
  } catch (error) {
    throw typeof error === "string" ? new Error(error) : error
  }
}

export async function exportProfile(): Promise<boolean> {
  const dialog = await import("@tauri-apps/plugin-dialog")
  const path = await dialog.save({ title: "Export QuotaBar Profile", filters, defaultPath: "QuotaBar Profile.json" })
  if (!path) return false
  const { plugins, layout, descriptors } = currentLayout()
  const portable: PortableProfile = {
    schema: PROFILE_SCHEMA,
    ...exportProfilePreferences(useAppPreferencesStore.getState(), useUsagePresentationStore.getState()),
    providers: exportProfileLayout(plugins, layout, descriptors),
  }
  const { writeTextFile } = await import("@tauri-apps/plugin-fs")
  await writeTextFile(path, JSON.stringify(portable, null, 2) + "\n")
  return true
}

// A returned preview means available providers changed during the review and needs confirmation again.
export function applyProfile(preview: ProfilePreview): Promise<ProfilePreview | null> {
  return runPluginSettingsOperation(async () => {
    const { preview: latest, settings, providerLayout } = prepareProfile(preview.profile)
    if (latest.skipped !== preview.skipped || JSON.stringify(latest.bindings) !== JSON.stringify(preview.bindings)) return latest

    const { preferences, usage } = settings
    const { plugins, layout } = providerLayout
    await saveProfileSettings(preferences, usage, latest.providers ? plugins : undefined, latest.providers ? layout : undefined)
    if (latest.settings) {
      useAppPreferencesStore.setState(preferences)
      useUsagePresentationStore.setState(usage)
    }
    if (latest.providers) {
      useModernLayoutStore.getState().setFromPersisted(layout)
      useAppPluginStore.getState().setPluginSettings(plugins)
    }
    return null
  })
}
