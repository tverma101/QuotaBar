import { useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { disable as disableAutostart } from "@tauri-apps/plugin-autostart"
import { useTranslation } from "react-i18next"
import { DEFAULT_GLOBAL_SHORTCUT, DEFAULT_START_ON_LOGIN, resetAllUserPreferences } from "@/lib/settings"
import { useAlwaysUpdateStore } from "@/stores/always-update-store"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"
import { hydrateModernLayoutStore } from "@/stores/modern-layout-store"

export function useResetAllSettings(onResetComplete?: () => void) {
  const { t } = useTranslation();
  const resetState = useAppPreferencesStore((s) => s.resetState);
  const [busy, setBusy] = useState(false);

  const reset = async () => {
    setBusy(true);
    try {
      const message = t("settings.resetAll.confirm");
      const confirmed = isTauri()
        ? await (await import("@tauri-apps/plugin-dialog")).confirm(message, {
            title: t("settings.resetAll.title"), kind: "warning",
          })
        : window.confirm(message);
      if (!confirmed) return;
      await resetAllUserPreferences();
      resetState();
      useUsagePresentationStore.getState().reset();
      useAlwaysUpdateStore.setState({ alwaysUpdate: false });
      onResetComplete?.();
      if (isTauri()) {
        try {
          await invoke("update_global_shortcut", { shortcut: DEFAULT_GLOBAL_SHORTCUT });
        } catch (e) {
          console.error("update global shortcut after reset:", e);
        }
        try {
          await invoke("set_hide_from_screen_share", { enabled: false });
        } catch (e) {
          console.error("clear Hide From Screen Share after reset:", e);
        }
        try {
          await invoke("set_codex_auto_reset_enabled", { value: false });
        } catch (e) {
          console.error("clear Codex automatic resets after reset:", e);
        }
      }
      await hydrateModernLayoutStore();
      if (isTauri() && !DEFAULT_START_ON_LOGIN) {
        try {
          await disableAutostart();
        } catch (e) {
          console.error("disable autostart after reset:", e);
        }
      }
    } catch (e) {
      console.error(e);
    } finally {
      setBusy(false);
    }
  };

  return { busy, reset };
}
