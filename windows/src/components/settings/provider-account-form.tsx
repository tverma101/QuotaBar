import { useEffect, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { openUrl } from "@tauri-apps/plugin-opener"
import { Button } from "@/components/ui/button"
import { multiAccountCredentialsGuideUrl } from "@/lib/docs-links"

export type ProviderAccountCredentialInput = {
  label?: string;
  registeredInstanceId?: string;
  accessToken: string;
  refreshToken: string;
  sessionKey: string;
};

export type AccountFormState =
  | {
    mode: "add";
    /** Row `plugin.id` where "Add account" was clicked (inline form anchor). */
    openedFromPluginId: string;
    id: string;
    baseProviderId: string;
    providerName: string;
    label: string;
    accessToken: string;
    refreshToken: string;
    sessionKey: string;
  }
  | {
    mode: "credentials";
    id: string;
    baseProviderId: string;
    providerName: string;
    label: string;
    accessToken: string;
    refreshToken: string;
    sessionKey: string;
  }
  | {
    mode: "rename";
    id: string;
    baseProviderId: string;
    providerName: string;
    label: string;
  };

/** Plugin list row to render the account form under (add = row that opened the form; others = that account's row). */
export function accountFormAnchorPluginId(form: AccountFormState): string {
  return form.mode === "add" ? form.openedFromPluginId : form.id;
}

/** Only a main card can drop its saved login; an extra account has nothing to fall back to. */
function useHasSavedCredentials(form: AccountFormState) {
  const id = form.mode === "credentials" && form.id === form.baseProviderId ? form.id : null;
  const [savedId, setSavedId] = useState<string | null>(null);
  useEffect(() => {
    if (!id || !isTauri()) return;
    let cancelled = false;
    void invoke<{ instanceId: string; hasAccessToken: boolean; hasRefreshToken: boolean; hasSessionKey: boolean }[]>(
      "list_provider_accounts", { baseProviderId: id },
    ).then((accounts) => {
      const saved = accounts?.find((account) => account.instanceId === id);
      if (!cancelled && saved && (saved.hasAccessToken || saved.hasRefreshToken || saved.hasSessionKey)) setSavedId(id);
    }).catch((error) => console.error("Failed to read saved credentials:", error));
    return () => { cancelled = true; };
  }, [id]);
  return id !== null && savedId === id;
}

export function ProviderAccountForm({
  form,
  onChange,
  onCancel,
  onSubmit,
  onClearCredentials,
  devMockCredentialHint = false,
  busy = false,
  error,
}: {
  form: AccountFormState;
  onChange: (form: AccountFormState) => void;
  onCancel: () => void;
  onSubmit: () => void;
  onClearCredentials?: () => void;
  devMockCredentialHint?: boolean;
  busy?: boolean;
  error?: string | null;
}) {
  const hasSavedCredentials = useHasSavedCredentials(form);
  const isRename = form.mode === "rename";
  const title =
    form.mode === "add"
      ? `Add ${form.providerName} account`
      : form.mode === "credentials"
        ? `Set ${form.providerName} credentials`
        : `Rename ${form.providerName} account`;

  return (
    <form
      className="space-y-2 rounded-md border border-border bg-card px-3 py-2"
      onSubmit={(event) => {
        event.preventDefault();
        onSubmit();
      }}
    >
      <div>
        <h4 className="text-sm font-medium">{title}</h4>
        {!isRename ? (
          <p className="text-xs text-muted-foreground">
            Tokens are encrypted at rest (AES-256-GCM). The encryption key is stored in your OS keychain or credential
            manager; account data on disk is not readable plaintext.
          </p>
        ) : null}
        {devMockCredentialHint ? (
          <p className="text-xs text-amber-800 dark:text-amber-200">
            Dev server: Mock mode is on — Save stores placeholder credentials, not what you typed. Remove{" "}
            <code className="font-mono">VITE_PROVIDER_ACCOUNT_DEV_MOCK</code> from your dev command or{" "}
            <code className="font-mono">.env</code> and restart to save real tokens.
          </p>
        ) : null}
        {!isRename && form.mode === "credentials" ? (
          <p className="text-xs text-muted-foreground">
            Saved tokens are never shown here for security. Empty fields when you reopen this dialog are
            normal — paste only when you want to replace stored credentials.
          </p>
        ) : null}
        {form.mode !== "rename" ? (
          form.baseProviderId === "cursor" || form.baseProviderId === "claude" ? (
            <p className="text-xs text-muted-foreground">
              <button
                type="button"
                className="text-primary underline underline-offset-2 hover:no-underline"
                onClick={() => openUrl(multiAccountCredentialsGuideUrl()).catch(console.error)}
              >
                Step-by-step: where to copy tokens (opens GitHub)
              </button>
            </p>
          ) : (
            <p className="text-xs text-muted-foreground">
              Paste an API key or OAuth access token for this account. Use refresh token when the provider supports
              token rotation.
            </p>
          )
        ) : null}
      </div>
      <label className="block space-y-1 text-xs text-muted-foreground">
        <span>Account label</span>
        <input
          className="w-full rounded-md border border-border bg-background px-2 py-1.5 text-sm text-foreground outline-none focus:border-ring"
          value={form.label}
          placeholder="Work"
          onChange={(event) => onChange({ ...form, label: event.target.value } as AccountFormState)}
        />
      </label>
      {isRename && form.id === form.baseProviderId ? (
        <p className="text-xs text-muted-foreground">Leave empty to show the provider name only.</p>
      ) : null}
      {!isRename && (
        <>
          <label className="block space-y-1 text-xs text-muted-foreground">
            <span>Access token</span>
            <input
              className="w-full rounded-md border border-border bg-background px-2 py-1.5 text-sm text-foreground outline-none focus:border-ring"
              value={form.accessToken}
              placeholder={form.baseProviderId === "perplexity" ? "Session cookie or Bearer token" : "Bearer token"}
              autoComplete="off"
              onChange={(event) => onChange({ ...form, accessToken: event.target.value })}
            />
          </label>
          {form.baseProviderId === "perplexity" ? (
            <p className="text-xs text-muted-foreground">
              macOS auto-detects from the app. On Windows/Linux, paste a perplexity.ai{" "}
              <code className="font-mono">next-auth</code> session cookie here instead.{" "}
              <button
                type="button"
                className="text-primary underline underline-offset-2 hover:no-underline"
                onClick={() => openUrl(multiAccountCredentialsGuideUrl()).catch(console.error)}
              >
                Where to copy it from (opens GitHub)
              </button>
            </p>
          ) : null}
          <label className="block space-y-1 text-xs text-muted-foreground">
            <span>Refresh token (optional)</span>
            <input
              className="w-full rounded-md border border-border bg-background px-2 py-1.5 text-sm text-foreground outline-none focus:border-ring"
              value={form.refreshToken}
              autoComplete="off"
              onChange={(event) => onChange({ ...form, refreshToken: event.target.value })}
            />
          </label>
        {(form.baseProviderId === "cursor" || form.baseProviderId === "cursor-nightly") ? (
          <label className="block space-y-1 text-xs text-muted-foreground">
            <span>Session key (optional)</span>
            <input
              className="w-full rounded-md border border-border bg-background px-2 py-1.5 text-sm text-foreground outline-none focus:border-ring"
              value={form.sessionKey}
              autoComplete="off"
              onChange={(event) => onChange({ ...form, sessionKey: event.target.value })}
            />
          </label>
        ) : null}
      </>
      )}
      {error ? <p role="alert" className="text-xs text-destructive">{error}</p> : null}
      <div className="flex justify-end gap-2">
        {hasSavedCredentials && onClearCredentials ? (
          <Button type="button" variant="ghost" size="sm" className="mr-auto" onClick={onClearCredentials} disabled={busy}>
            Remove Saved Credentials
          </Button>
        ) : null}
        <Button type="button" variant="outline" size="sm" onClick={onCancel} disabled={busy}>
          Cancel
        </Button>
        <Button type="submit" size="sm" disabled={busy}>
          {busy ? "Saving…" : "Save"}
        </Button>
      </div>
    </form>
  );
}
