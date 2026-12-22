import AppKit
import os
import SwiftUI

extension NSOpenPanel {
    /// The system panel that grants read access. It starts beside `folder`,
    /// where it can be selected (inside it, nothing is selected and Allow has
    /// nothing to choose); hidden ones such as ~/.gemini are otherwise hard to reach.
    static func readAccess(title: String, message: String, beside folder: URL) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = "Allow Read Access"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = folder.deletingLastPathComponent()
        return panel
    }
}

/// Asks macOS for a provider's main folder, the same way wherever it is asked.
enum ProviderFolderPicker {
    enum Outcome: Equatable { case cancelled, allowed, refused(String) }

    private static let log = Logger(subsystem: "io.github.ai-usage", category: "folders")

    @MainActor
    static func choose(_ folder: ProviderFolder) -> Outcome {
        let panel = NSOpenPanel.readAccess(
            title: "Allow \(folder.name)",
            message: "Select “\(folder.suggestedURL.lastPathComponent)”, then click Allow Read Access.",
            beside: folder.suggestedURL
        )
        let response = panel.runModal()
        log.notice("\(folder.rawValue, privacy: .public) panel: response \(response.rawValue, privacy: .public), url \(panel.url?.path ?? "none", privacy: .public)")
        guard response == .OK, let url = panel.url else { return .cancelled }
        do {
            try save(url, for: folder)
        } catch {
            log.error("\(folder.rawValue, privacy: .public) folder refused: \(error.localizedDescription, privacy: .public)")
            return .refused(error.localizedDescription)
        }
        // An account removed earlier comes back with its folder.
        if folder == .codex { Preferences.shared.addCodexProfile(path: CodexProfile.defaultNormalizedPath) }
        return .allowed
    }

    static func save(_ url: URL, for folder: ProviderFolder, access: ProviderFolderAccess = .shared) throws {
        // Any Codex profile has auth.json: another account's must not become the main one.
        if folder == .codex, CodexProfile.normalizedPath(url.path) != folder.suggestedURL.path,
           FileManager.default.isReadableFile(atPath: url.appendingPathComponent(folder.fileName).path) {
            throw ProviderFolderAccess.AccessError.otherAccount(
                chosen: url.lastPathComponent, provider: folder.name, select: folder.suggestedURL.lastPathComponent
            )
        }
        try access.select(url, for: folder)
    }
}

/// The folder a provider's page reads, whether macOS allows it, and the button to allow it.
struct FolderAccessRow: View {
    let owner: String
    let path: String
    let grant: FolderGrant
    /// Why the last choice was refused, or why an allowed folder gives nothing.
    var problem: String?
    /// nil where the folder leaves only with its account.
    var remove: (() -> Void)?
    var choose: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Folder access").font(.system(size: 13))
                    Text(ProviderFolderRow.abbreviated(path) ?? path)
                        .font(.system(size: 11).monospaced())
                        .foregroundStyle(Glass.ink(0.72))
                        .lineLimit(1).truncationMode(.middle).help(path)
                }
                Spacer(minLength: 8)
                ForEach(Self.actions(grant, removable: remove != nil, choosable: choose != nil), id: \.self) { action in
                    switch action {
                    case .remove:
                        GlassLink(title: "Remove") { remove?() }
                            .accessibilityLabel("Remove \(owner) folder access")
                    case .chooseAgain:
                        GlassButton(label: "Choose again…") { choose?() }
                            .accessibilityLabel("Choose \(owner) folder again")
                    case .allow, .allowAgain:
                        GlassButton(label: action == .allow ? "Allow…" : "Allow again…", prominent: true) { choose?() }
                            .accessibilityLabel("Allow \(owner): choose its folder")
                    }
                }
            }
            Text(note)
                .font(.system(size: 11))
                .foregroundStyle(problem != nil || grant == .lost ? Pace.warn : Glass.ink(0.62))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    enum Action { case remove, chooseAgain, allow, allowAgain }

    /// The buttons a grant offers. A lost grant can still be forgotten without
    /// allowing it again; a folder that leaves only with its account offers no
    /// other once allowed.
    static func actions(_ grant: FolderGrant, removable: Bool, choosable: Bool) -> [Action] {
        var actions: [Action] = grant != .none && removable ? [.remove] : []
        switch grant {
        case .allowed: if removable && choosable { actions.append(.chooseAgain) }
        case .lost: if choosable { actions.append(.allowAgain) }
        case .none: if choosable { actions.append(.allow) }
        }
        return actions
    }

    private var note: String {
        if let problem { return problem }
        switch grant {
        case .none: return ProviderFolder.accessNote
        case .allowed: return "Read-only access allowed"
        case .lost: return ProviderFolder.lostAccessNote
        }
    }
}

struct ProviderFolderRow: View {
    let folder: ProviderFolder
    @EnvironmentObject private var store: UsageStore
    @State private var grant = FolderGrant.none
    @State private var grantedPath: String?
    @State private var missingFile: String?
    /// Kept until the next choice: a refresh must not replace it with the generic prompt.
    @State private var refusal: String?

    var body: some View {
        FolderAccessRow(
            owner: folder.name,
            path: grantedPath ?? folder.suggestedPath,
            grant: grant,
            problem: refusal ?? missingFile,
            remove: {
                ProviderFolderAccess.shared.remove(folder)
                refusal = nil
                update()
                store.connectionsChanged()
            },
            choose: {
                switch ProviderFolderPicker.choose(folder) {
                case .cancelled: return
                case .refused(let reason): refusal = reason
                case .allowed:
                    refusal = nil
                    update()
                    store.connectionsChanged()
                }
            }
        )
        .onAppear { update() }
        .onChange(of: store.isRefreshing) { _, refreshing in
            if !refreshing { update() }
        }
    }

    private func update() {
        let access = ProviderFolderAccess.shared
        grant = access.grant(folder)
        grantedPath = access.grantedPath(folder)
        missingFile = access.missingFileNote(folder)
    }

    static func abbreviated(_ path: String?) -> String? {
        guard let path else { return nil }
        let home = ProfileFolderIdentity.userHome
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
