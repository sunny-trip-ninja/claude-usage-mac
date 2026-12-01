import AppKit
import ClaudeUsageCore
import Combine
import Foundation

@MainActor
final class AppState: ObservableObject {
    struct PendingOAuth: Equatable {
        let account: Account
        let isReconnecting: Bool
        let authorization: OAuthAuthorization
    }

    struct RefreshFailure {
        let message: String
        let needsSignIn: Bool
    }

    @Published private(set) var accounts: [Account] = []
    @Published private(set) var snapshots: [UUID: AccountSnapshot] = [:]
    @Published private(set) var errors: [UUID: RefreshFailure] = [:]
    @Published private(set) var refreshing: [UUID: UUID] = [:]
    @Published var globalError: String?
    @Published private(set) var pendingOAuth: PendingOAuth?
    @Published private(set) var completingOAuth = false
    @Published var compactMode: Bool {
        didSet { defaults.set(compactMode, forKey: Self.compactModeDefaultsKey) }
    }

    private static let accountsDefaultsKey = "accounts.v1"
    private static let compactModeDefaultsKey = "compactMode"
    private let defaults: UserDefaults
    private let client: AnthropicClient
    private let openURL: (URL) -> Bool
    private let readOAuthCredential: (UUID) throws -> OAuthCredential
    private let saveOAuthCredential: (OAuthCredential, UUID) throws -> Void

    init(
        loadPersistedAccounts: Bool = true,
        startBackgroundTasks: Bool = true,
        defaults: UserDefaults = .standard,
        client: AnthropicClient = AnthropicClient(),
        openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        readOAuthCredential: @escaping (UUID) throws -> OAuthCredential = {
            try SecretStore.read(OAuthCredential.self, for: $0)
        },
        saveOAuthCredential: @escaping (OAuthCredential, UUID) throws -> Void = {
            try SecretStore.save($0, for: $1)
        }
    ) {
        self.defaults = defaults
        self.client = client
        self.openURL = openURL
        self.readOAuthCredential = readOAuthCredential
        self.saveOAuthCredential = saveOAuthCredential
        compactMode = defaults.bool(forKey: Self.compactModeDefaultsKey)
        if startBackgroundTasks {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
        if loadPersistedAccounts { loadAccounts() }
        if startBackgroundTasks {
            Task { await refreshAll() }
            Task { await refreshLoop() }
        }
    }

    var menuPercent: Int? {
        let values = snapshots.values.compactMap { snapshot -> Double? in
            guard case .plan(let usage) = snapshot else { return nil }
            return usage.highestUtilization
        }
        guard let maximum = values.max() else { return nil }
        return Int(maximum.rounded())
    }

    func importCurrentClaudeLogin(name: String) async -> Bool {
        do {
            let credential = try ClaudeCredentialImporter.current()
            let account = Account(name: name.trimmingCharacters(in: .whitespacesAndNewlines), kind: .claudePlan)
            try saveOAuthCredential(credential, account.id)
            accounts.append(account)
            persistAccounts()
            await refresh(account)
            return true
        } catch {
            globalError = error.localizedDescription
            return false
        }
    }

    func beginOAuthLogin(name: String, useSSO: Bool, reconnecting account: Account? = nil) -> Bool {
        guard pendingOAuth == nil else { return false }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let account {
            guard account.kind == .claudePlan, accounts.contains(account) else { return false }
        } else if cleanName.isEmpty {
            globalError = "Enter a name for this account."
            return false
        }
        globalError = nil
        do {
            let authorization = try OAuthAuthorization.make(useSSO: useSSO)
            pendingOAuth = PendingOAuth(
                account: account ?? Account(name: cleanName, kind: .claudePlan),
                isReconnecting: account != nil,
                authorization: authorization
            )
            guard openURL(authorization.authorizationURL) else {
                cancelOAuthLogin()
                globalError = "The browser could not be opened."
                return false
            }
            return true
        } catch {
            globalError = error.localizedDescription
            return false
        }
    }

    func completeOAuthLogin(code: String) async -> Bool {
        guard !completingOAuth else { return false }
        guard let pendingOAuth else {
            globalError = "This login attempt expired. Start browser login again."
            return false
        }
        completingOAuth = true
        globalError = nil
        do {
            let credential = try await client.exchangeOAuthCode(
                code,
                authorization: pendingOAuth.authorization
            )
            guard self.pendingOAuth == pendingOAuth else { return false }
            let account = pendingOAuth.account
            try saveOAuthCredential(credential, account.id)
            if pendingOAuth.isReconnecting {
                // Invalidate any refresh that started with the previous credential.
                refreshing[account.id] = nil
                errors[account.id] = nil
                snapshots[account.id] = nil
            } else {
                accounts.append(account)
                persistAccounts()
            }
            cancelOAuthLogin()
            await refresh(account)
            return true
        } catch {
            guard self.pendingOAuth == pendingOAuth else { return false }
            completingOAuth = false
            globalError = error.localizedDescription
            return false
        }
    }

    func cancelOAuthLogin() {
        pendingOAuth = nil
        completingOAuth = false
        globalError = nil
    }

    func clearGlobalError() { globalError = nil }

    func addEnterprise(name: String, apiKey: String) async -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanKey.isEmpty else {
            globalError = "Enter an account name and Analytics API key."
            return false
        }
        let account = Account(name: cleanName, kind: .enterpriseAnalytics)
        do {
            try SecretStore.save(AnalyticsCredential(apiKey: cleanKey), for: account.id)
            accounts.append(account)
            persistAccounts()
            await refresh(account)
            return true
        } catch {
            globalError = error.localizedDescription
            return false
        }
    }

    func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for account in accounts {
                group.addTask { await self.refresh(account) }
            }
        }
    }

    func refresh(_ account: Account) async {
        guard accounts.contains(account), refreshing[account.id] == nil else { return }
        let refreshID = UUID()
        refreshing[account.id] = refreshID
        defer {
            if refreshing[account.id] == refreshID { refreshing[account.id] = nil }
        }
        do {
            switch account.kind {
            case .claudePlan:
                let credential = try readOAuthCredential(account.id)
                let result = try await client.fetchPlanUsage(using: credential)
                guard refreshing[account.id] == refreshID else { return }
                if result.credential != credential {
                    try saveOAuthCredential(result.credential, account.id)
                }
                snapshots[account.id] = .plan(result.usage)
            case .enterpriseAnalytics:
                let credential = try SecretStore.read(AnalyticsCredential.self, for: account.id)
                let usage = try await client.fetchTeamUsage(apiKey: credential.apiKey)
                guard refreshing[account.id] == refreshID else { return }
                snapshots[account.id] = .team(usage)
            }
            errors[account.id] = nil
        } catch {
            guard refreshing[account.id] == refreshID else { return }
            let needsSignIn: Bool
            switch error {
            case UsageError.unauthorized, UsageError.missingSecret:
                needsSignIn = account.kind == .claudePlan
            default:
                needsSignIn = false
            }
            errors[account.id] = RefreshFailure(
                message: needsSignIn ? "Sign in again to reconnect this account." : error.localizedDescription,
                needsSignIn: needsSignIn
            )
            if needsSignIn { snapshots[account.id] = nil }
        }
    }

    func remove(_ account: Account) {
        if let pendingOAuth, pendingOAuth.account.id == account.id {
            cancelOAuthLogin()
        }
        refreshing[account.id] = nil
        try? SecretStore.delete(for: account.id)
        accounts.removeAll { $0.id == account.id }
        snapshots[account.id] = nil
        errors[account.id] = nil
        persistAccounts()
    }

    func quit() { NSApp.terminate(nil) }

    private func refreshLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(300))
            await refreshAll()
        }
    }

    private func loadAccounts() {
        guard let data = defaults.data(forKey: Self.accountsDefaultsKey),
              let decoded = try? JSONDecoder().decode([Account].self, from: data) else { return }
        accounts = decoded
    }

    private func persistAccounts() {
        guard let data = try? JSONEncoder().encode(accounts) else { return }
        defaults.set(data, forKey: Self.accountsDefaultsKey)
    }
}
