#if APP_STORE
import SwiftUI

/// Every provider the Store edition reads, each with its own way in. The
/// sandbox reads nothing the person has not selected, so nothing can be
/// detected before this. Claude and Codex rows also add further accounts.
struct ConnectProvidersSheet: View {
    /// Closes the sheet on the OpenRouter page, where its key is typed.
    let onAddKey: () -> Void
    @EnvironmentObject private var store: UsageStore
    @ObservedObject private var preferences = Preferences.shared
    @Environment(\.dismiss) private var dismiss
    @State private var grants: [ProviderFolder: FolderGrant] = [:]
    @State private var refusals: [ProviderFolder: String] = [:]
    /// Why the last additional Claude or Codex folders were not added.
    @State private var addRefusals: [AccountProvider: [String]] = [:]
    @State private var askedClaude = false

    /// Opens by itself once, and only for someone who has allowed nothing yet.
    @MainActor
    static func shouldOpenByItself(preferences: Preferences = .shared, access: ProviderFolderAccess = .shared) -> Bool {
        guard !preferences.offeredFolderAccess, !preferences.showSampleData else { return false }
        return !ProviderFolder.allCases.contains(where: access.isSelected)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Connect your providers").font(.system(size: 20, weight: .semibold))
            Text("Every provider the app supports. Allow the ones you use and skip the rest. \(ProviderFolder.accessNote)")
                .font(.system(size: 12)).foregroundStyle(Glass.ink(0.6))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6).padding(.bottom, 14)
            claudeRow
            moreAccounts(.claude)
            ForEach(ProviderFolder.allCases, id: \.self) { folder in
                folderRow(folder)
                if folder == .codex { moreAccounts(.codex) }
            }
            openRouterRow
            Divider()
            HStack {
                Spacer()
                GlassButton(label: "Done", prominent: true) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 14)
        }
        .padding(.horizontal, 28).padding(.top, 22).padding(.bottom, 16)
        .frame(width: 560)
        .background(Color(white: 0.17))
        .environment(\.colorScheme, .dark)
        .onAppear { update() }
    }

    /// The folder accounts a provider's row lists below its default one, which
    /// the row itself stands for even when it was removed. Setup tokens have no folder.
    static func extraAccounts(_ provider: AccountProvider, in accounts: [SettingsAccount]) -> [SettingsAccount] {
        accounts.filter { account in
            switch account.connection {
            case .claude(let entry):
                return provider == .claude && account.id != ClaudeProfile.defaultKeychainService
                    && !ClaudeProfile.isTokenOnlyPath(entry.normalizedPath, stateDirectory: UsageStore.stateDirectory)
            case .codex: return provider == .codex && account.id != CodexProfile.defaultID
            default: return false
            }
        }
    }

    /// A provider's additional accounts, and the button that adds more.
    private func moreAccounts(_ provider: AccountProvider) -> some View {
        let accounts = accounts
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(Self.extraAccounts(provider, in: accounts)) { account in
                HStack {
                    Text(account.name).font(.system(size: 12)).lineLimit(1)
                    Spacer(minLength: 8)
                    if account.folderIsLost {
                        Text("Needs attention").font(.system(size: 11)).foregroundStyle(Pace.warn)
                    } else {
                        done("Allowed")
                    }
                }
            }
            ForEach(addRefusals[provider] ?? [], id: \.self) { refusal in
                Text(refusal).font(.system(size: 11)).foregroundStyle(Pace.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button { addAnother(provider, existingIDs: Set(accounts.map(\.id))) } label: {
                Text("+ Add another \(provider.rawValue) account…")
                    .font(.system(size: 11)).underline().foregroundStyle(Glass.ink(0.75))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 42).padding(.bottom, 10)
    }

    private var claudeRow: some View {
        let provider = provider(ClaudeProfile.defaultKeychainService)
        let connected = provider?.loggedIn == true
        let failed = askedClaude && !connected && !store.isRefreshing
        return row(
            kind: "claude", name: "Claude",
            detail: "No folder needed, macOS asks for its Keychain login",
            problem: failed ? "No Claude Code login could be read. Sign in with Claude Code, then connect again and click Allow." : nil
        ) {
            if connected {
                done("Connected")
            } else {
                GlassButton(label: "Connect…", enabled: !store.isRefreshing, spinning: askedClaude && store.isRefreshing) {
                    askedClaude = true
                    Preferences.shared.addClaudeProfile(path: ClaudeProfile.defaultNormalizedPath)
                    store.retryKeychainAccess()
                }
            }
        }
    }

    private func folderRow(_ folder: ProviderFolder) -> some View {
        let grant = grants[folder] ?? .none
        return row(
            kind: folder == .opencode ? "opencode-go" : folder.rawValue, name: folder.name,
            detail: folder.suggestedPath, isPath: true,
            problem: refusals[folder] ?? (grant == .lost ? ProviderFolder.lostAccessNote : nil)
        ) {
            if grant == .allowed {
                done("Allowed")
            } else {
                GlassButton(label: grant == .lost ? "Allow again…" : "Allow…") { choose(folder) }
                    .accessibilityLabel("Allow \(folder.name): choose its folder")
            }
        }
    }

    private var openRouterRow: some View {
        row(kind: "openrouter", name: "OpenRouter", detail: "No folder needed. Uses an API key.") {
            if store.hasSavedOpenRouterKey {
                done("Connected")
            } else {
                GlassButton(label: "Add key…") {
                    onAddKey()
                    dismiss()
                }
            }
        }
    }

    private func row(
        kind: String, name: String, detail: String, isPath: Bool = false, problem: String? = nil,
        @ViewBuilder action: () -> some View
    ) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                BrandMark(provider: kind, size: 18)
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.system(size: 13, weight: .medium))
                    Text(detail)
                        .font(isPath ? .system(size: 11).monospaced() : .system(size: 11))
                        .foregroundStyle(Glass.ink(0.62))
                        .lineLimit(1).truncationMode(.middle)
                    if let problem {
                        Text(problem).font(.system(size: 11)).foregroundStyle(Pace.warn)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                action()
            }
            .padding(.vertical, 9)
        }
    }

    private func done(_ label: String) -> some View {
        Label(label, systemImage: "checkmark")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Pace.good)
    }

    private var accounts: [SettingsAccount] {
        SettingsAccount.catalog(
            report: store.accountsReport, preferences: preferences,
            discoveredClaudePaths: store.discoveredClaudePaths,
            discoveredCodexPaths: store.discoveredCodexPaths
        )
    }

    private func addAnother(_ provider: AccountProvider, existingIDs: Set<String>) {
        guard let result = AccountFolderPicker.addSeveral(for: provider, existingIDs: existingIDs) else { return }
        addRefusals[provider] = result.refusals
        if result.added { store.connectionsChanged() }
    }

    private func provider(_ id: String) -> Provider? {
        store.accountsReport?.providers.first { $0.id == id }
    }

    private func choose(_ folder: ProviderFolder) {
        switch ProviderFolderPicker.choose(folder) {
        case .cancelled: return
        case .refused(let reason): refusals[folder] = reason
        case .allowed:
            refusals[folder] = nil
            update()
            store.connectionsChanged()
        }
    }

    private func update() {
        for folder in ProviderFolder.allCases { grants[folder] = ProviderFolderAccess.shared.grant(folder) }
    }
}
#endif
