import SwiftUI

/// A Codex account's sign-in problem with one clearly labeled action. The provider runtime owns the
/// exact Codex home; this row only starts Codex's own browser sign-in (or re-checks the saved
/// credential in place), then refreshes that account's limits.
struct CodexSignInRow: View {
    @Environment(WidgetDataStore.self) private var dataStore
    @AppStorage(AccountNamePrivacySetting.key) private var maskAccountNames = AccountNamePrivacySetting.defaultValue
    let providerID: String
    let accountName: String
    var maskedAccountName: String? = nil
    let notice: String
    var requiresBrowser = true

    private var displayedAccountName: String {
        guard maskAccountNames else { return accountName }
        if let maskedAccountName { return maskedAccountName }
        return AccountNameText.splitAccountSuffix(accountName)?.family ?? "Codex"
    }

    var body: some View {
        let runner = CodexReloginRunner.shared
        let label = displayedAccountName
        if let scope = dataStore.codexReloginCredentialScope(for: providerID) {
            let home = scope.home
            let running = runner.runningHomes.contains(home)
            let checking = runner.checkingHomes.contains(home)
            let problem = runner.credentialProblems[home]
            let canRetry = problem?.retryWithoutBrowser ?? !requiresBrowser
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 8) {
                    Text(running ? "Finish signing in to \(label) in your browser."
                         : checking ? "Checking \(label)'s sign-in…"
                         : problem?.message ?? notice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if running {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Button("Cancel") {
                                runner.cancel(home: home)
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.mini)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Cancel sign-in for \(label)")
                        }
                    } else if checking {
                        ProgressView().controlSize(.mini)
                    } else {
                        Button(canRetry ? "Retry" : "Sign In") {
                            if canRetry {
                                retry(runner: runner, scope: scope, recheckCredential: problem?.requiresCredentialCheck == true)
                            } else {
                                signIn(runner: runner, scope: scope)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .accessibilityLabel(canRetry ? "Retry \(label)" : "Sign In to \(label)")
                        .accessibilityIdentifier("codex-sign-in-\(providerID)")
                    }
                }
                if let failure = runner.failure(for: home) {
                    Text(failure)
                        .font(.caption2)
                        .foregroundStyle(Theme.notice)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            Text(notice)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private typealias Scope = (home: String, expectedIdentity: String?, allowKeychain: Bool)

    private func retry(runner: CodexReloginRunner, scope: Scope, recheckCredential: Bool) {
        let dataStore = dataStore
        let providerID = providerID
        Task { @MainActor in
            await withManualRefresh {
                await runner.checkCredentials(home: scope.home) {
                    await Self.verify(dataStore: dataStore, providerID: providerID, scope: scope,
                                      verifySavedCredential: recheckCredential)
                }
            }
        }
    }

    private func signIn(runner: CodexReloginRunner, scope: Scope) {
        let providerID = providerID
        runner.begin(home: scope.home) { [weak dataStore] in
            guard let dataStore else {
                return CodexReloginRunner.VerificationProblem(
                    message: "QuotaBar reloaded before sign-in could be verified. Retry the credential check.",
                    retryWithoutBrowser: true,
                    requiresCredentialCheck: true
                )
            }
            return await Self.verify(dataStore: dataStore, providerID: providerID, scope: scope,
                                     verifySavedCredential: true)
        }
    }

    @MainActor
    private static func verify(
        dataStore: WidgetDataStore,
        providerID: String,
        scope: Scope,
        verifySavedCredential: Bool
    ) async -> CodexReloginRunner.VerificationProblem? {
        if verifySavedCredential {
            let observer = DefaultAccountObserver()
            let credential = await loadOffMainActor {
                observer.inspectCodexHome(scope.home, expectedIdentity: scope.expectedIdentity,
                                          allowKeychain: scope.allowKeychain)
            }
            if let problem = CodexReloginRunner.verificationProblem(for: credential) {
                return problem
            }
        }
        let outcome = await withThrottledPanelMeters {
            await dataStore.refresh(
                providerID: providerID,
                force: true,
                bypassSnapshotCache: true,
                bypassFailureBackoff: true
            )
        }
        return CodexReloginRunner.quotaVerificationProblem(
            refreshed: outcome == .refreshed,
            liveError: dataStore.codexLiveQuotaError(for: providerID),
            snapshot: dataStore.snapshots[providerID]
        )
    }
}
