import AppKit
import Foundation
import SwiftUI

@MainActor
enum SettingsTests {
    static func run() {
        testWindowReopensWithoutLosingState()
        testDiscoveryFiltersAndDeduplicatesProfiles()
        testAccountConnectionStatuses()
        testAccountCatalogRetainsDisconnectedProviders()
        testDefaultFolderIdentityAndReconnectValidation()
        testTokenOnlyIdentityAndBlankLabels()
        testRemovedProfilesAreNotPreselected()
        testAdditionalAccountsFollowTheirProvider()
        testAccountsAreNamedAfterTheirFolder()
        #if APP_STORE
        testSeveralFoldersAreAddedAtOnce()
        testConnectSheetOpensByItselfOnce()
        testConnectSheetListsExtraFolderAccounts()
        #endif
    }

    private static func testWindowReopensWithoutLosingState() {
        let app = NSApplication.shared
        let previousPolicy = app.activationPolicy()
        app.setActivationPolicy(.prohibited)
        defer { app.setActivationPolicy(previousPolicy) }
        let settings = SettingsWindow { AnyView(Text("Settings regression fixture")) }
        settings.show()
        guard let first = app.windows.first(where: { $0.title == "Tokens on Track Settings" }) else {
            fail("Settings must open a regular window")
        }
        let frame = NSRect(x: 120, y: 140, width: 950, height: 620)
        first.setFrame(frame, display: false)
        first.close()
        settings.show()
        let windows = app.windows.filter { $0.title == "Tokens on Track Settings" }
        check(windows.count == 1, "Reopening settings must not create duplicate windows")
        check(windows[0] === first, "Reopening must retain the window and its navigation state")
        check(first.frame == frame, "Reopening must preserve the resized window frame")
        check(first.minSize.width >= 900 && first.minSize.height >= 560, "The window must fit account details at its minimum size")
        first.close()
    }

    private static func testDiscoveryFiltersAndDeduplicatesProfiles() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let claude = root.appendingPathComponent("claude")
            let codex = root.appendingPathComponent("codex")
            let missingAuth = root.appendingPathComponent("empty-codex")
            for directory in [claude, codex, missingAuth] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let auth = codex.appendingPathComponent("auth.json")
            let contents = Data("fixture: discovery must not parse or rewrite credentials".utf8)
            try contents.write(to: auth)
            let found = AccountDiscovery.profiles(
                claudePaths: [claude.path, claude.path + "/./", auth.path, root.appendingPathComponent("absent").path],
                codexPaths: [codex.path, codex.path + "/./", missingAuth.path]
            )
            check(found.count == 2, "Discovery must find both profile types once and skip invalid folders")
            check(found.map(\.id) == [ClaudeProfile.keychainService(for: claude.path), CodexProfile.providerID(for: codex.path)],
                  "Discovered identities must match account catalog identities")
            check(try Data(contentsOf: auth) == contents, "Discovery must leave auth files unchanged")
            check(AccountDiscovery.profiles(claudePaths: [], codexPaths: []).isEmpty, "Empty discovery must produce no candidates")
        } catch { fail("Discovery fixture failed: \(error)") }
    }

    private static func testAccountConnectionStatuses() {
        func account(_ provider: Provider?) -> SettingsAccount {
            SettingsAccount(id: "Codex", kind: "codex", brand: "Codex", name: "Work", provider: provider,
                            connection: .codex(.init(normalizedPath: "/fixture/codex", providerID: "Codex", source: .configured, preferenceRank: 1)))
        }
        var provider = Provider(name: "Codex")
        check(account(nil).status == "Not connected", "Missing providers need setup status")
        check(account(provider).status == "Not connected", "A profile without a login is not connected")
        provider.loggedIn = true
        check(account(provider).status == "Needs attention", "Rejected logins need actionable status")
        provider.stale = true
        provider.ok = true
        check(account(provider).status == "Stale reading", "Carried readings must be identified")
        check(account(provider).statusColor == Pace.warn, "A carried reading must not have a healthy connection color")
        provider.ok = true
        provider.stale = false
        check(account(provider).status == "Connected", "Successful accounts must show connected")
        var lost = account(provider)
        lost.accessLost = true
        check(lost.status == "Needs attention" && lost.statusColor == Pace.warn, "A folder macOS closed must show, even beside a good reading")
    }

    private static func testAccountCatalogRetainsDisconnectedProviders() {
        let catalog = SettingsAccount.catalog(report: nil, preferences: .shared)
        for id in [Fetcher.openCodeGoID, Fetcher.openRouterID, Fetcher.cursorID] {
            let account = catalog.first { $0.id == id }
            check(account != nil && account?.status == "Not connected", "\(id) must remain configurable before login")
        }
        check(Set(catalog.map(\.id)).count == catalog.count, "Account list identities must be unique")
    }

    private static func testDefaultFolderIdentityAndReconnectValidation() {
        for folder in [".claude", ".codex"] {
            let canonical = "/Users/person/Library/Containers/app/Data/\(folder)"
            let selected = ProfileFolderIdentity.canonicalPath(
                "/Users/person/\(folder)", defaultPath: canonical,
                defaultFolderName: folder, userHome: "/Users/person"
            )
            check(selected == canonical, "Real default folders must retain their default identity in a sandbox")
            let custom = ProfileFolderIdentity.canonicalPath(
                "/Users/person/work-profile", defaultPath: canonical,
                defaultFolderName: folder, userHome: "/Users/person"
            )
            check(custom == "/Users/person/work-profile", "Custom profiles must keep separate identities")
            do { try ProfileFolderIdentity.validate(selected, expectedPath: canonical) }
            catch { fail("The same profile must be accepted for reauthorization") }
            do {
                try ProfileFolderIdentity.validate(custom, expectedPath: canonical)
                fail("A reconnect must reject a different account's folder")
            } catch {}
        }
    }

    private static func testTokenOnlyIdentityAndBlankLabels() {
        let root = URL(fileURLWithPath: "/fixture/state")
        let tokenPath = root.appendingPathComponent("accounts/\(UUID().uuidString)").path
        check(ClaudeProfile.isTokenOnlyPath(tokenPath, stateDirectory: root), "Standalone token accounts must be recognized without a folder")
        check(!ClaudeProfile.isTokenOnlyPath("/fixture/.claude", stateDirectory: root), "CLI profiles must keep their folder-based connection")
        check(!ClaudeProfile.isTokenOnlyPath(tokenPath, stateDirectory: URL(fileURLWithPath: "/other/state")), "Only this app's reserved identities are token-only")
        check(ClaudeProfile.tokenAccountLabel(" \n ") == "Claude", "Blank token account labels must not expose the UUID")
        check(ClaudeProfile.tokenAccountLabel(" Work ") == "Work", "Token account labels must be trimmed")
    }

    private static func testRemovedProfilesAreNotPreselected() {
        let removed = DetectedAccount(provider: .claude, path: "/fixture/removed")
        let existing = DetectedAccount(provider: .codex, path: "/fixture/existing")
        let fresh = DetectedAccount(provider: .codex, path: "/fixture/fresh")
        let selected = AccountDiscovery.preselectedIDs([removed, existing, fresh], existingIDs: [existing.id], ignoredIDs: [removed.id])
        check(selected == [fresh.id], "Removed profiles must require a deliberate selection before being added again")
    }

    private static func testAdditionalAccountsFollowTheirProvider() {
        func account(_ id: String, _ kind: String) -> SettingsAccount {
            SettingsAccount(id: id, kind: kind, brand: kind, name: id, provider: nil, connection: .cursor)
        }
        let list = [account("claude-main", "claude"), account("claude-2", "claude"), account("claude-3", "claude"),
                    account("codex-main", "codex"), account("cursor", "cursor")]
        check(SettingsAccount.additionalIDs(list) == ["claude-2", "claude-3"], "Only accounts after a provider's first are additional")
        check(SettingsAccount.additional(of: "claude", in: list).map(\.id) == ["claude-2", "claude-3"], "A provider lists its additional accounts in order")
        check(SettingsAccount.additional(of: "codex", in: list).isEmpty, "A provider with one account has no additional ones")
    }

    private static func testAccountsAreNamedAfterTheirFolder() {
        func label(_ path: String) -> String? { DetectedAccount(provider: .claude, path: path).folderLabel }
        check(label("/fixture/.claude-work") == "Claude Work", "An added folder must name its account")
        check(label("/fixture/.codex-side_project") == "Codex Side Project", "Every separator splits words")
        check(label(ClaudeProfile.defaultNormalizedPath) == nil && label(CodexProfile.defaultNormalizedPath) == nil, "The default folder says nothing about the account")
    }

    #if APP_STORE
    private static func testSeveralFoldersAreAddedAtOnce() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folders = [".claude-work", ".claude-home", ".claude-known", "Documents"].map(root.appendingPathComponent)
        defer {
            for folder in folders { ClaudeAccountAccess.shared.removeBookmark(for: ClaudeProfile.normalizedPath(folder.path)) }
            try? FileManager.default.removeItem(at: root)
        }
        do {
            for folder in folders {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                if folder.lastPathComponent != "Documents" {
                    try Data("{}".utf8).write(to: folder.appendingPathComponent(".claude.json"))
                }
            }
        } catch { fail("Fixture failed: \(error)") }
        let known = DetectedAccount(provider: .claude, path: ClaudeProfile.normalizedPath(folders[2].path))
        let result = AccountFolderPicker.saveSeveral(folders, for: .claude, existingIDs: [known.id])
        check(result.accounts.map(\.folderLabel) == ["Claude Work", "Claude Home"], "Every valid folder must become an account: \(result.accounts.map(\.path))")
        check(result.refusals == ["“.claude-known” is already added.", "“Documents” is not a Claude folder: it has no .claude.json."],
              "Each refused folder must say why: \(result.refusals)")
        check(result.accounts.allSatisfy { ClaudeAccountAccess.shared.bookmark(for: $0.path) != nil }, "Access to added folders must be kept")
        check(ClaudeAccountAccess.shared.bookmark(for: known.path) == nil, "Refused folders must not be kept")

        // Codex already lists its main account before its folder is allowed:
        // picking ~/.codex here must allow it, not claim it is there already.
        let codex = root.appendingPathComponent(".codex-work")
        let path = CodexProfile.normalizedPath(codex.path)
        defer { CodexAccountAccess.shared.removeBookmark(for: path) }
        do {
            try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: codex.appendingPathComponent("auth.json"))
        } catch { fail("Fixture failed: \(error)") }
        let listed: Set<String> = [CodexProfile.providerID(for: path)]
        check(AccountFolderPicker.saveSeveral([codex], for: .codex, existingIDs: listed).refusals.isEmpty, "A listed Codex account without access must be allowed again")
        check(AccountFolderPicker.saveSeveral([codex], for: .codex, existingIDs: listed).refusals == ["“.codex-work” is already added."], "Once readable it is already added")
    }

    private static func testConnectSheetOpensByItselfOnce() {
        let suite = "ConnectSheetTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let preferences = Preferences.shared
        let offered = preferences.offeredFolderAccess
        let sample = preferences.showSampleData
        defer {
            defaults.removePersistentDomain(forName: suite)
            preferences.offeredFolderAccess = offered
            preferences.showSampleData = sample
        }
        let access = ProviderFolderAccess(defaults: defaults)
        preferences.offeredFolderAccess = false
        preferences.showSampleData = false
        check(ConnectProvidersSheet.shouldOpenByItself(access: access), "The first visit without any folder must offer them")
        preferences.showSampleData = true
        check(!ConnectProvidersSheet.shouldOpenByItself(access: access), "Sample data needs no folder")
        preferences.showSampleData = false
        defaults.set(Data(), forKey: ProviderFolder.antigravity.bookmarkKey)
        check(!ConnectProvidersSheet.shouldOpenByItself(access: access), "Someone who allowed a folder is already set up")
        defaults.removeObject(forKey: ProviderFolder.antigravity.bookmarkKey)
        preferences.offeredFolderAccess = true
        check(!ConnectProvidersSheet.shouldOpenByItself(access: access), "The sheet must not come back by itself")
    }

    private static func testConnectSheetListsExtraFolderAccounts() {
        func codex(_ path: String) -> SettingsAccount {
            let entry = CodexProfile.Entry(normalizedPath: path, providerID: CodexProfile.providerID(for: path), source: .configured, preferenceRank: 0)
            return SettingsAccount(id: entry.id, kind: "codex", brand: "Codex", name: path, provider: nil, connection: .codex(entry))
        }
        let custom = codex("/fixture/.codex-work")
        check(ConnectProvidersSheet.extraAccounts(.codex, in: [custom]).map(\.id) == [custom.id],
              "A custom Codex account stays listed when the default one was removed")
        check(ConnectProvidersSheet.extraAccounts(.codex, in: [codex(CodexProfile.defaultNormalizedPath), custom]).map(\.id) == [custom.id],
              "The default account is the row itself, not an extra one")
        check(ConnectProvidersSheet.extraAccounts(.claude, in: [custom]).isEmpty, "Each row lists only its own provider")
    }
    #endif

    private static func check(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
    }
    private static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}
