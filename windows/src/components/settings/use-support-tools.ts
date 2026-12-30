import { useEffect, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { writeText } from "@tauri-apps/plugin-clipboard-manager"
import { DEFAULT_LOG_LEVEL, isLogLevel, type LogLevel } from "@/lib/log-level"
import { formatOsDiagnosticsLine, type OsDiagnosticsPayload } from "@/lib/os-diagnostics-format"
import { formatLogTailClipboard, formatTriagePrompt } from "@/lib/support-issue-paste"

export const LOCAL_API_BASE = "http://127.0.0.1:6736"
export const LOCAL_API_ENDPOINTS = ["/v1/usage", "/v1/limits", "/v1/insights", "/v1/history/quota", "/v1/history/daily"] as const

export function useLocalApiCopy() {
  const [message, setMessage] = useState<string | null>(null);

  const copy = async (path: string) => {
    setMessage(null);
    const cmd = `curl -sS ${LOCAL_API_BASE}${path}`;
    try {
      await writeText(cmd);
      setMessage(`Copied: ${path}`);
    } catch (e) {
      console.error(e);
      setMessage("Clipboard failed");
    }
  };

  return { message, copy };
}

/** Log level, log copying and diagnostics, shared by the Classic and Modern Settings. */
export function useSupportTools() {
  const [supportBundleMessage, setSupportBundleMessage] = useState<string | null>(null);
  const [logLevel, setLogLevel] = useState<LogLevel>(DEFAULT_LOG_LEVEL);
  const [logPathMessage, setLogPathMessage] = useState<string | null>(null);
  const [troubleshootingOsLine, setTroubleshootingOsLine] = useState<string | null>(null);

  useEffect(() => {
    if (!isTauri()) return;
    let cancelled = false;
    void (async () => {
      try {
        const raw = await invoke<OsDiagnosticsPayload>("get_os_diagnostics");
        if (cancelled) return;
        setTroubleshootingOsLine(formatOsDiagnosticsLine(raw));
      } catch (e) {
        console.error("get_os_diagnostics:", e);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, []);

  useEffect(() => {
    if (!isTauri()) return;
    let cancelled = false;
    void invoke<string>("get_log_level")
      .then((level) => {
        if (!cancelled && isLogLevel(level)) setLogLevel(level);
      })
      .catch(console.error);
    return () => {
      cancelled = true;
    };
  }, []);

  const handleLogLevelChange = async (level: LogLevel) => {
    setLogPathMessage(null);
    if (!isTauri()) return;
    try {
      await invoke("set_log_level", { level });
      setLogLevel(level);
    } catch (e) {
      console.error("set_log_level:", e);
      setLogPathMessage(e instanceof Error ? e.message : String(e));
    }
  };

  const copyBundle = async (format: (bundle: Record<string, unknown>) => string, copied: string) => {
    setSupportBundleMessage(null);
    if (!isTauri()) {
      setSupportBundleMessage("Support bundle is only available in the desktop app.");
      return;
    }
    let bundle: Record<string, unknown>;
    try {
      bundle = await invoke<Record<string, unknown>>("get_support_bundle_json");
    } catch (e) {
      console.error("get_support_bundle_json:", e);
      const msg = e instanceof Error ? e.message : String(e);
      setSupportBundleMessage(`Could not build bundle: ${msg}`);
      return;
    }
    const text = format(bundle);
    try {
      await writeText(text);
      setSupportBundleMessage(copied);
    } catch (e) {
      console.error("clipboard writeText (Tauri):", e);
      try {
        await navigator.clipboard.writeText(text);
        setSupportBundleMessage("Copied to clipboard (browser API fallback).");
      } catch (e2) {
        console.error("navigator.clipboard.writeText:", e2);
        const msg = e instanceof Error ? e.message : String(e);
        setSupportBundleMessage(`Bundle built but clipboard failed: ${msg}`);
      }
    }
  };

  const copyLogTail = () => copyBundle(formatLogTailClipboard, "Copied redacted log tail.");
  const copyTriagePrompt = () => copyBundle(formatTriagePrompt, "Copied. Paste it into your coding agent.");

  const copyLogPath = async () => {
    setLogPathMessage(null);
    if (!isTauri()) {
      setLogPathMessage("Log path is only available in the desktop app.");
      return;
    }
    try {
      const path = await invoke<string>("get_log_path");
      await writeText(path);
      setLogPathMessage("Copied log file path.");
    } catch (e) {
      console.error("get_log_path:", e);
      setLogPathMessage(e instanceof Error ? e.message : String(e));
    }
  };

  const revealLog = async () => {
    setLogPathMessage(null);
    if (!isTauri()) {
      setLogPathMessage("Reveal log is only available in the desktop app.");
      return;
    }
    try {
      await invoke("reveal_log_in_folder");
      setLogPathMessage("Opened log folder.");
    } catch (e) {
      console.error("reveal_log_in_folder:", e);
      setLogPathMessage(e instanceof Error ? e.message : String(e));
    }
  };

  return {
    logLevel, changeLogLevel: handleLogLevelChange, copyLogTail, copyTriagePrompt, copyLogPath, revealLog,
    osLine: troubleshootingOsLine, bundleMessage: supportBundleMessage, logMessage: logPathMessage,
  };
}
