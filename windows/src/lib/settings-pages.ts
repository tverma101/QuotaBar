/** The Modern Settings pages, in index order. `history` opens from Privacy & History. */
export const SETTINGS_PAGES = [
  "general", "appearance", "tray", "usage", "notifications", "accounts", "privacy", "tools",
] as const

export type SettingsPageId = typeof SETTINGS_PAGES[number] | "history"
