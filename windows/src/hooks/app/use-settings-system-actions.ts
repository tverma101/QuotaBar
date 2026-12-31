import { useCallback, useRef, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import {
  getEnabledPluginIds,
  saveAutoUpdateInterval,
  saveGlobalShortcut,
  saveStartHidden,
  saveStartOnLogin,
  type AutoUpdateIntervalMinutes,
  type GlobalShortcut,
  type PluginSettings,
} from "@/lib/settings"

import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

type UseSettingsSystemActionsArgs = {
  pluginSettings: PluginSettings | null
  setAutoUpdateInterval: (value: AutoUpdateIntervalMinutes) => void
  setAutoUpdateNextAt: (value: number | null) => void
  setGlobalShortcut: (value: GlobalShortcut) => void
  setStartHidden: (value: boolean) => void
  setStartOnLogin: (value: boolean) => void
  applyStartOnLogin: (value: boolean) => Promise<void>
}

export function useSettingsSystemActions({
  pluginSettings,
  setAutoUpdateInterval,
  setAutoUpdateNextAt,
  setGlobalShortcut,
  setStartHidden,
  setStartOnLogin,
  applyStartOnLogin,
}: UseSettingsSystemActionsArgs) {
  const [startOnLoginError, setStartOnLoginError] = useState<string | null>(null)
  const startOnLoginRequestRef = useRef(0)
  const pendingStartOnLoginApplyRef = useRef<Promise<void> | null>(null)

  const handleAutoUpdateIntervalChange = useCallback((value: AutoUpdateIntervalMinutes) => {
    setAutoUpdateInterval(value)

    if (pluginSettings) {
      const enabledIds = getEnabledPluginIds(
        pluginSettings,
        useAppPluginStore.getState().pluginsMeta,
      )
      if (enabledIds.length > 0) {
        setAutoUpdateNextAt(Date.now() + value * 60_000)
      } else {
        setAutoUpdateNextAt(null)
      }
    }

    void saveAutoUpdateInterval(value).catch((error) => {
      console.error("Failed to save auto-update interval:", error)
    })
  }, [pluginSettings, setAutoUpdateInterval, setAutoUpdateNextAt])

  const handleGlobalShortcutChange = useCallback(async (value: GlobalShortcut) => {
    const previous = useAppPreferencesStore.getState().globalShortcut
    if (value === previous || !isTauri()) return
    await invoke("update_global_shortcut", { shortcut: value })
    try {
      await saveGlobalShortcut(value)
    } catch (error) {
      // Keep the live accelerator aligned with the previously saved preference.
      try {
        await invoke("update_global_shortcut", { shortcut: previous })
      } catch (rollbackError) {
        console.error("Failed to restore the previous global shortcut:", rollbackError)
        throw new Error("The shortcut couldn’t be saved or restored. Restart QuotaBar to load the saved shortcut.")
      }
      throw error
    }
    setGlobalShortcut(value)
  }, [setGlobalShortcut])

  const handleStartOnLoginChange = useCallback((value: boolean) => {
    const request = ++startOnLoginRequestRef.current
    setStartOnLogin(value)
    setStartOnLoginError(null)
    void saveStartOnLogin(value).catch((error) => {
      console.error("Failed to save start on login:", error)
      if (startOnLoginRequestRef.current === request) {
        setStartOnLoginError(error instanceof Error ? error.message : String(error))
      }
    })
    // OS autostart changes must apply in click order; two overlapping
    // read-then-write calls can leave the OS on the first toggle's value.
    const apply = () => applyStartOnLogin(value)
    const previous = pendingStartOnLoginApplyRef.current
    const run = previous ? previous.then(apply) : apply()
    const settled = Promise.resolve(run).catch((error) => {
      console.error("Failed to update start on login:", error)
      if (startOnLoginRequestRef.current === request) {
        setStartOnLoginError(error instanceof Error ? error.message : String(error))
      }
    })
    pendingStartOnLoginApplyRef.current = settled
    void settled.finally(() => {
      if (pendingStartOnLoginApplyRef.current === settled) {
        pendingStartOnLoginApplyRef.current = null
      }
    })
  }, [applyStartOnLogin, setStartOnLogin])

  const handleStartHiddenChange = useCallback((value: boolean) => {
    setStartHidden(value)
    void saveStartHidden(value).catch((error) => {
      console.error("Failed to save start hidden:", error)
    })
  }, [setStartHidden])

  return {
    handleAutoUpdateIntervalChange,
    handleGlobalShortcutChange,
    handleStartHiddenChange,
    handleStartOnLoginChange,
    startOnLoginError,
  }
}
