import AppKit
import os
import SwiftUI

struct ProviderFolderRow: View {
    let folder: ProviderFolder
    @EnvironmentObject private var store: UsageStore
    @State private var status = ""
    @State private var selected = false
    @State private var grantedPath: String?
    /// Why the last choice was refused, kept until the next one: a refresh
    /// must not replace it with the generic prompt.
    @State private var choiceError: String?
    private static let log = Logger(subsystem: "io.github.ai-usage", category: "folders")

    var body: some View {
        Group {
            if selected { grantedRow } else { connectSteps }
        }
        .onAppear { updateStatus() }
        .onChange(of: store.isRefreshing) { _, refreshing in
            if !refreshing { updateStatus() }
        }
    }

    private var grantedRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(Self.abbreviated(grantedPath) ?? folder.suggestedPath).font(.system(size: 13))
                Spacer()
                GlassLink(title: "Remove") {
                    ProviderFolderAccess.shared.remove(folder)
                    updateStatus()
                    store.connectionsChanged()
                }
                .accessibilityLabel("Remove \(folder.name) folder access")
                GlassButton(label: "Choose again…") { chooseFolder() }
                    .accessibilityLabel("Choose \(folder.name) folder again")
            }
            statusText
        }
    }

    /// Not connected yet: one obvious button, nothing to read.
    private var connectSteps: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(folder.notGrantedLabel).font(.system(size: 13))
                Spacer()
                GlassButton(label: "Connect \(folder.name)…", systemImage: "folder", prominent: true) { chooseFolder() }
                    .accessibilityLabel("Connect \(folder.name): choose its folder")
            }
            if choiceError != nil { statusText }
            Text(ProviderFolder.accessNote)
                .font(.system(size: 11))
                .foregroundStyle(Glass.ink(0.62))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusText: some View {
        Text(status)
            .font(.system(size: 11))
            .foregroundStyle(Glass.ink(0.62))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func updateStatus() {
        selected = ProviderFolderAccess.shared.isSelected(folder)
        grantedPath = selected ? ProviderFolderAccess.shared.grantedPath(folder) : nil
        status = selected ? ProviderFolderAccess.shared.status(folder) : choiceError ?? ""
    }

    static func abbreviated(_ path: String?) -> String? {
        guard let path else { return nil }
        let home = ProfileFolderIdentity.userHome
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Connect \(folder.name)"
        panel.message = "Select \(folder.suggestedURL.lastPathComponent), then click Allow Read Access."
        panel.prompt = "Allow Read Access"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        // Start beside the folder, where it can be selected (inside it,
        // nothing is selected and Allow has nothing to choose); hidden ones
        // such as ~/.gemini are otherwise hard to reach. The real home, not
        // NSHomeDirectory, which points inside the sandbox.
        panel.directoryURL = folder.suggestedURL.deletingLastPathComponent()
        let response = panel.runModal()
        Self.log.notice("\(folder.rawValue, privacy: .public) panel: response \(response.rawValue, privacy: .public), url \(panel.url?.path ?? "none", privacy: .public)")
        guard response == .OK, let url = panel.url else { return }
        do {
            try ProviderFolderAccess.shared.select(url, for: folder)
            choiceError = nil
            updateStatus()
            store.connectionsChanged()
        } catch {
            Self.log.error("\(folder.rawValue, privacy: .public) folder refused: \(error.localizedDescription, privacy: .public)")
            choiceError = error.localizedDescription
            status = error.localizedDescription
        }
    }
}
