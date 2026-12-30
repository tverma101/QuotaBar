import { isTauri } from "@tauri-apps/api/core"

// Local dev builds must opt in. There is no update feed on the other platforms.
export function updaterEnabled(windows: boolean): boolean {
  return windows && isTauri() && (import.meta.env.PROD || import.meta.env.VITE_UPDATER_IN_DEV === "true")
}
