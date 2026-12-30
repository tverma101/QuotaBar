import { useRef, useState } from "react"
import { KeyboardSensor, PointerSensor, useSensor, useSensors, type DragEndEvent } from "@dnd-kit/core"
import { arrayMove, sortableKeyboardCoordinates } from "@dnd-kit/sortable"
import type { RegisteredCodexAccount } from "@/components/settings/codex-enrollment"
import type { AccountFormState } from "@/components/settings/provider-account-form"
import { buildDevMockProviderCredentials, shouldApplyProviderAccountDevMock } from "@/lib/provider-account-dev-mock"
import type { SettingsPageProps } from "@/pages/settings"
import { useHoldViewOnHide } from "@/stores/app-ui-store"

type ProviderAccountArgs = Pick<SettingsPageProps,
  | "plugins" | "onReorder" | "onAddProviderAccount" | "onUpdateProviderAccountCredentials"
  | "onRenameProviderAccount" | "onRemoveProviderAccount" | "onClearProviderCredentials">

/** Adding, renaming, removing and reordering accounts, shared by the Classic and Modern Settings. */
export function useProviderAccounts({
  plugins,
  onReorder,
  onAddProviderAccount,
  onUpdateProviderAccountCredentials,
  onRenameProviderAccount,
  onRemoveProviderAccount,
  onClearProviderCredentials,
}: ProviderAccountArgs) {
  const [accountForm, setAccountForm] = useState<AccountFormState | null>(null);
  useHoldViewOnHide(accountForm !== null);
  const [accountSaving, setAccountSaving] = useState(false);
  const accountSavingRef = useRef(false);
  const [accountError, setAccountError] = useState<string | null>(null);
  const [accountToRemove, setAccountToRemove] = useState<{ id: string; name: string } | null>(null);
  const [removingAccount, setRemovingAccount] = useState(false);
  const removingAccountRef = useRef(false);
  const [removeAccountError, setRemoveAccountError] = useState<string | null>(null);
  const [devMockSaveNotice, setDevMockSaveNotice] = useState<string | null>(null);
  const sensors = useSensors(
    useSensor(PointerSensor),
    useSensor(KeyboardSensor, {
      coordinateGetter: sortableKeyboardCoordinates,
    })
  );

  const handleDragEnd = (event: DragEndEvent) => {
    const { active, over } = event;

    if (over && active.id !== over.id) {
      const oldIndex = plugins.findIndex((item) => item.id === active.id);
      const newIndex = plugins.findIndex((item) => item.id === over.id);
      if (oldIndex === -1 || newIndex === -1) return;
      const next = arrayMove(plugins, oldIndex, newIndex);
      onReorder(next.map((item) => item.id));
    }
  };

  const openAddAccountForm = (baseProviderId: string, openedFromPluginId: string) => {
    if (accountSavingRef.current) return;
    setAccountError(null);
    setDevMockSaveNotice(null);
    const basePlugin = plugins.find((plugin) => plugin.id === baseProviderId);
    const providerName = basePlugin?.name ?? baseProviderId;
    setAccountForm({
      mode: "add",
      openedFromPluginId,
      id: baseProviderId,
      baseProviderId,
      providerName,
      label: "Work",
      accessToken: "",
      refreshToken: "",
      sessionKey: "",
    });
  };

  const openCredentialForm = (id: string) => {
    if (accountSavingRef.current) return;
    setAccountError(null);
    setDevMockSaveNotice(null);
    const plugin = plugins.find((item) => item.id === id);
    if (!plugin) return;
    const isBase = plugin.id === plugin.baseProviderId;
    const displayLabel = plugin.instanceLabel;
    const persistableLabel = isBase
      ? displayLabel && plugin.name.endsWith(` (${displayLabel})`)
        ? plugin.name.slice(0, -(displayLabel.length + 3))
        : plugin.name
      : (displayLabel ?? plugin.name);
    setAccountForm({
      mode: "credentials",
      id,
      baseProviderId: plugin.baseProviderId,
      providerName: plugin.name,
      label: persistableLabel,
      accessToken: "",
      refreshToken: "",
      sessionKey: "",
    });
  };

  const openRenameForm = (id: string) => {
    if (accountSavingRef.current) return;
    setAccountError(null);
    const plugin = plugins.find((item) => item.id === id);
    if (!plugin) return;
    setAccountForm({
      mode: "rename",
      id,
      baseProviderId: plugin.baseProviderId,
      providerName: plugin.name,
      label: plugin.instanceLabel ?? "",
    });
  };

  const submitAccountForm = async () => {
    if (!accountForm || accountSavingRef.current) return;
    setAccountError(null);
    const label = accountForm.label.trim();
    if (accountForm.mode === "rename") {
      const isBase = accountForm.id === accountForm.baseProviderId;
      if (!label && !isBase) return;
      onRenameProviderAccount(accountForm.id, label);
      setAccountForm(null);
      return;
    }
    if (!label) return;
    const devMock = shouldApplyProviderAccountDevMock();
    const rawAccess = accountForm.accessToken.trim();
    const rawRefresh = accountForm.refreshToken.trim();
    const rawSession = accountForm.sessionKey.trim();
    if (!devMock && !rawAccess && !rawRefresh && !rawSession) return;

    const input = devMock
      ? buildDevMockProviderCredentials(label)
      : {
          label,
          accessToken: accountForm.accessToken,
          refreshToken: accountForm.refreshToken,
          sessionKey: accountForm.sessionKey,
        };
    if (devMock) {
      setDevMockSaveNotice("Saved mock credential placeholders (dev server only).");
    }
    if (accountForm.mode === "add") {
      accountSavingRef.current = true;
      setAccountSaving(true);
      try {
        await onAddProviderAccount(accountForm.baseProviderId, input);
      } catch {
        setAccountError("The account couldn’t be saved. Your entries are still here; try again.");
        return;
      } finally {
        accountSavingRef.current = false;
        setAccountSaving(false);
      }
    } else {
      onUpdateProviderAccountCredentials(accountForm.id, input);
    }
    setAccountForm(null);
  };

  /** Returns a main card to the sign-in QuotaBar detects on this computer. */
  async function clearSavedCredentials() {
    if (accountForm?.mode !== "credentials" || accountSavingRef.current) return;
    accountSavingRef.current = true;
    setAccountSaving(true);
    setAccountError(null);
    try {
      await onClearProviderCredentials(accountForm.id);
      setAccountForm(null);
    } catch {
      setAccountError("The saved credentials couldn’t be removed. Try again.");
    } finally {
      accountSavingRef.current = false;
      setAccountSaving(false);
    }
  }

  async function confirmAccountRemoval() {
    if (!accountToRemove || removingAccountRef.current) return;
    removingAccountRef.current = true;
    setRemovingAccount(true);
    setRemoveAccountError(null);
    try {
      await onRemoveProviderAccount(accountToRemove.id);
      setAccountToRemove(null);
    } catch (error) {
      setRemoveAccountError(error instanceof Error
        ? error.message : "The account couldn’t be removed. Try again.");
    } finally {
      removingAccountRef.current = false;
      setRemovingAccount(false);
    }
  }

  async function addRegisteredCodexAccount({ instanceId, label }: RegisteredCodexAccount) {
    await onAddProviderAccount("codex", {
      label,
      registeredInstanceId: instanceId,
      accessToken: "",
      refreshToken: "",
      sessionKey: "",
    });
  }

  return {
    sensors, handleDragEnd, addRegisteredCodexAccount, devMockSaveNotice,
    openAdd: openAddAccountForm, openCredentials: openCredentialForm, openRename: openRenameForm,
    form: accountForm, saving: accountSaving, error: accountError, submit: submitAccountForm, clearCredentials: clearSavedCredentials,
    changeForm: (next: AccountFormState) => { if (!accountSavingRef.current) setAccountForm(next); },
    closeForm: () => {
      setDevMockSaveNotice(null);
      setAccountError(null);
      setAccountForm(null);
    },
    toRemove: accountToRemove, removing: removingAccount, removeError: removeAccountError,
    confirmRemoval: confirmAccountRemoval,
    askToRemove: (id: string) => {
      setRemoveAccountError(null);
      setAccountToRemove({ id, name: plugins.find((plugin) => plugin.id === id)?.name ?? id });
    },
    cancelRemoval: () => { if (!removingAccountRef.current) setAccountToRemove(null); },
  };
}

export type ProviderAccounts = ReturnType<typeof useProviderAccounts>
