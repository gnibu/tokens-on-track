import Foundation
import Darwin

/// The picker returns the real home, while sandbox ~ expansion names the container.
enum ProfileFolderIdentity {
    static var userHome: String {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        let requested = sysconf(_SC_GETPW_R_SIZE_MAX)
        var buffer = [CChar](repeating: 0, count: requested > 0 ? Int(requested) : 16384)
        return buffer.withUnsafeMutableBufferPointer { storage in
            guard getpwuid_r(getuid(), &entry, storage.baseAddress, storage.count, &result) == 0,
                  result != nil, let home = entry.pw_dir else { return NSHomeDirectory() }
            return String(cString: home)
        }
    }

    static func canonicalPath(
        _ path: String, defaultPath: String, defaultFolderName: String, userHome: String = userHome
    ) -> String {
        let realDefault = URL(fileURLWithPath: userHome).appendingPathComponent(defaultFolderName).path
        return path == realDefault ? defaultPath : path
    }

    static func validate(_ path: String, expectedPath: String?) throws {
        if let expectedPath, path != expectedPath { throw SelectionError.wrongProfile(expectedPath) }
    }

    private enum SelectionError: LocalizedError {
        case wrongProfile(String)
        var errorDescription: String? {
            switch self {
            case .wrongProfile(let path): return "Choose this account’s profile folder: \(path)"
            }
        }
    }
}

enum ProviderFolder: String, CaseIterable {
    case codex, cursor, antigravity

    var name: String {
        switch self {
        case .codex: return "Codex"
        case .cursor: return "Cursor"
        case .antigravity: return "Antigravity"
        }
    }

    /// What the grant is read for; its presence also proves the right folder.
    var fileName: String {
        switch self {
        case .codex: return "auth.json"
        case .cursor: return "state.vscdb"
        // The app's data folder; the IDE's sits beside it as antigravity-ide.
        case .antigravity: return "antigravity"
        }
    }

    /// Any of these in the chosen folder makes it the right one.
    var markers: [String] {
        self == .antigravity ? [AntigravityServer.appFolder, AntigravityServer.ideFolder] : [fileName]
    }

    var suggestedPath: String {
        switch self {
        case .codex: return "~/.codex"
        case .cursor: return "~/Library/Application Support/Cursor/User/globalStorage"
        case .antigravity: return "~/.gemini"
        }
    }

    /// The suggested folder in the real home, where the open panel starts.
    var suggestedURL: URL {
        URL(fileURLWithPath: ProfileFolderIdentity.userHome)
            .appendingPathComponent(String(suggestedPath.dropFirst(2)))
    }

    /// The row's label before a grant. Cursor also reads a key saved in
    /// Settings, so a missing folder does not make it disconnected.
    var notGrantedLabel: String {
        self == .antigravity ? "Not connected" : "Select the \(name) app folder"
    }

    /// Why the App Store version asks for a folder, shown wherever one must be chosen.
    static let accessNote = "macOS only lets the app read folders you select. Access is read-only and can be removed."

    var bookmarkKey: String { "providerFolder.\(rawValue)" }
}

/// Only bookmarks are persisted here. Provider credentials remain in their
/// original files. The security scope (not the lock) covers the entire read,
/// including SQLite's helper.
/// A folder grant survives the provider replacing its credential file.
final class ProviderFolderAccess: @unchecked Sendable {
    static let shared = ProviderFolderAccess()

    enum AccessError: LocalizedError {
        case notSelected, unavailable, wrongFolder(String), missingFile(ProviderFolder)

        var errorDescription: String? {
            switch self {
            case .notSelected: return "Choose the provider folder in Settings"
            case .unavailable: return "Folder access expired or was removed — choose it again in Settings"
            case .wrongFolder(let file): return "Choose the folder containing \(file)"
            case .missingFile(let folder): return "\(folder.fileName) not found — sign in to \(folder.name)"
            }
        }
    }

    struct BookmarkOperations {
        var create: (URL) throws -> Data = {
            try $0.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        var resolve: (Data) throws -> (url: URL, stale: Bool) = {
            var stale = false
            let url = try URL(resolvingBookmarkData: $0, options: [.withSecurityScope, .withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            return (url, stale)
        }
        var start: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
        var stop: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
    }

    private let defaults: UserDefaults
    private let bookmarks: BookmarkOperations
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard, bookmarks: BookmarkOperations = .init()) {
        self.defaults = defaults
        self.bookmarks = bookmarks
    }

    func isSelected(_ folder: ProviderFolder) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.data(forKey: folder.bookmarkKey) != nil
    }

    /// Called only with the directory returned by the system open panel.
    func select(_ url: URL, for folder: ProviderFolder) throws {
        lock.lock()
        defer { lock.unlock() }
        guard bookmarks.start(url) else { throw AccessError.unavailable }
        defer { bookmarks.stop(url) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              folder.markers.contains(where: {
                  FileManager.default.isReadableFile(atPath: url.appendingPathComponent($0).path)
              })
        else { throw AccessError.wrongFolder(folder.markers.joined(separator: " or ")) }
        // Keep the previous grant if validation or bookmark creation fails.
        let data = try bookmarks.create(url)
        defaults.set(data, forKey: folder.bookmarkKey)
    }

    func remove(_ folder: ProviderFolder) {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: folder.bookmarkKey)
    }

    func withFile<T>(for folder: ProviderFolder, _ read: (URL) throws -> T) throws -> T {
        try withFolder(for: folder) { url in
            let file = url.appendingPathComponent(folder.fileName)
            guard FileManager.default.isReadableFile(atPath: file.path) else { throw AccessError.missingFile(folder) }
            return try read(file)
        }
    }

    /// The granted folder itself, for providers whose file name changes
    /// (Antigravity names its address file after the port).
    func withFolder<T>(for folder: ProviderFolder, _ read: (URL) throws -> T) throws -> T {
        let url = try startAccess(folder)
        defer { bookmarks.stop(url) }
        // Read outside the lock: Cursor's read runs sqlite3, and the main
        // thread's status checks must not wait behind it.
        return try read(url)
    }

    /// Resolves the grant and starts its scope; the caller must stop it.
    private func startAccess(_ folder: ProviderFolder) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        guard let data = defaults.data(forKey: folder.bookmarkKey) else { throw AccessError.notSelected }
        let resolved: (url: URL, stale: Bool)
        do { resolved = try bookmarks.resolve(data) }
        catch { throw AccessError.unavailable }
        guard bookmarks.start(resolved.url) else { throw AccessError.unavailable }
        if resolved.stale {
            do { defaults.set(try bookmarks.create(resolved.url), forKey: folder.bookmarkKey) }
            catch {
                bookmarks.stop(resolved.url)
                throw AccessError.unavailable
            }
        }
        return resolved.url
    }

    /// The folder actually granted, which may differ from the suggestion.
    func grantedPath(_ folder: ProviderFolder) -> String? {
        try? withFolder(for: folder) { $0.path }
    }

    func status(_ folder: ProviderFolder) -> String {
        let allowed = "Read-only access allowed"
        do {
            if folder == .antigravity { return try withFolder(for: folder) { _ in allowed } }
            return try withFile(for: folder) { _ in allowed }
        }
        catch { return error.localizedDescription }
    }
}
