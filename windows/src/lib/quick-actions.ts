import { SETTINGS_PAGES, type SettingsPageId } from "@/lib/settings-pages"

export type QuickTarget =
  | { id: "dashboard" | "customize" | "history" | "speed" }
  | { id: "provider"; pluginId: string }
  | { id: "settings"; page?: SettingsPageId }

export type QuickAction = {
  title: string
  detail: string
  target: QuickTarget
  shortcut?: string
  keywords?: string
}

type Provider = { id: string; name: string; enabled: boolean }

const hints: Record<SettingsPageId, string> = {
  general: "launch startup hotkey refresh language",
  appearance: "color colour light dark glass density font theme",
  tray: "menu bar pins icon system tray",
  usage: "tokens cost spend currency periods reports",
  notifications: "alerts threshold reset",
  accounts: "codex claude login sign in account",
  privacy: "hide names save history retention",
  history: "retained data",
  tools: "diagnostics api portable import export",
}

/** Only visible names are searchable. Provider IDs can contain private labels. */
export function quickActions(providers: Provider[], pageTitle: (page: SettingsPageId) => string): QuickAction[] {
  const actions: QuickAction[] = [
    { title: "Usage History", detail: "Report", target: { id: "history" }, shortcut: "Ctrl+2", keywords: "spend cost tokens models dates chart" },
    { title: "Token Speed", detail: "Report", target: { id: "speed" }, shortcut: "Ctrl+3", keywords: "tps tok/s latency response time performance" },
    { title: "Customize", detail: "Providers", target: { id: "customize" }, keywords: "order arrange widgets accounts" },
    { title: "Saved Layouts", detail: "Settings", target: { id: "settings", page: "tools" }, keywords: "save restore profile preset snapshot rollback undo" },
    { title: "Dashboard", detail: "Home", target: { id: "dashboard" }, shortcut: "Ctrl+1", keywords: "overview" },
    { title: "Settings", detail: "Preferences", target: { id: "settings" }, shortcut: "Ctrl+," },
  ]
  for (const page of SETTINGS_PAGES) {
    actions.push({ title: pageTitle(page), detail: "Settings", target: { id: "settings", page }, keywords: hints[page] })
  }
  const count = new Map<string, number>()
  const ordinal = new Map<string, number>()
  for (const { name } of providers) count.set(name, (count.get(name) ?? 0) + 1)
  for (const { id, name, enabled } of providers) {
    const position = (ordinal.get(name) ?? 0) + 1
    ordinal.set(name, position)
    actions.push({
      title: count.get(name)! > 1 ? `${name} Account ${position}` : name,
      detail: enabled ? "Customize" : "Customize · Off",
      target: { id: "provider", pluginId: id }, keywords: "provider metrics widget pin",
    })
  }
  return actions
}

function normalize(text: string) {
  return text.toLowerCase().normalize("NFD").replace(/\p{M}/gu, "").trim()
}

/** Require every term, then rank exact titles, prefixes, substrings and aliases.
 * A tie preserves the user's provider order. */
export function findActions(actions: QuickAction[], query: string): QuickAction[] {
  const text = normalize(query)
  if (!text) return actions
  const terms = text.split(/\s+/)
  const hits: { action: QuickAction; score: number }[] = []
  for (const action of actions) {
    const title = normalize(action.title)
    const extras = normalize(action.detail + " " + (action.keywords ?? ""))
    let score = title === text ? 100 : 0
    for (const term of terms) {
      if (title.startsWith(term)) score += 8
      else if (title.includes(term)) score += 4
      else if (extras.includes(term)) score += 1
      else { score = 0; break }
    }
    if (score) hits.push({ action, score })
  }
  return hits.sort((a, b) => b.score - a.score).map(hit => hit.action)
}
