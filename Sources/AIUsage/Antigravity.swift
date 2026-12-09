import CryptoKit
import Foundation
import os

/// Google Antigravity keeps no quota on disk, and Google offers no public
/// quota API. Its local language server, running beside the app or the IDE,
/// answers the same requests the app's own quota panel makes, so the reading
/// lasts as long as Antigravity is open and the carried-over reading covers
/// the hours it is closed.
enum AntigravityUsage {
    static let notRunningMessage = "not running — open Antigravity to refresh"
    static let notAnsweringMessage = "Antigravity did not answer — open it to refresh"

    static func emptyNote(for code: Int) -> String {
        code == 401 || code == 403
            ? "Antigravity refused the request — restart it to refresh"
            : "no limit data"
    }

    private static let fiveHours = 5 * 3600
    private static let week = 7 * 86400

    /// `RetrieveUserQuotaSummary`: groups of models sharing a 5-hour and a
    /// weekly bucket. Each bucket becomes one row, scoped to its group.
    static func summaryWindows(from data: [String: Any]) -> [UsageWindow] {
        let root = (data["response"] as? [String: Any]) ?? data
        guard let groups = root["groups"] as? [[String: Any]] else { return [] }
        return groups.flatMap { group -> [UsageWindow] in
            let name = (group["displayName"] as? String) ?? (group["name"] as? String) ?? ""
            let model = groupName(name)
            let buckets = (group["buckets"] as? [[String: Any]]) ?? []
            return buckets.compactMap { bucket -> UsageWindow? in
                guard bucket["disabled"] as? Bool != true,
                      let remaining = remainingFraction(bucket)
                else { return nil }
                let id = [bucket["window"], bucket["bucketId"], bucket["id"], bucket["displayName"], bucket["name"]]
                    .compactMap { $0 as? String }
                    .joined(separator: " ")
                let seconds = bucketSeconds(id)
                let base = seconds == fiveHours ? "5h" : seconds == week ? "week" : "limit"
                return UsageWindow(
                    label: model.isEmpty ? base : "\(base) (\(model))",
                    percent: (1 - remaining) * 100,
                    resetsAt: epoch(bucket["resetTime"]),
                    windowSeconds: seconds,
                    model: model.isEmpty ? nil : model
                )
            }
            .sorted { ($0.windowSeconds ?? .max) < ($1.windowSeconds ?? .max) }
        }
    }

    /// `GetUserStatus` (under `userStatus.cascadeModelConfigData`) and
    /// `GetCommandModelConfigs` (top level) list a quota per model, with no
    /// window length. Models share their group's pool, so each group shows its
    /// most-used model; autocomplete, lite and image models are left out.
    static func modelWindows(from data: [String: Any]) -> [UsageWindow] {
        let status = data["userStatus"] as? [String: Any]
        let cascade = status?["cascadeModelConfigData"] as? [String: Any]
        let configs = (cascade?["clientModelConfigs"] as? [[String: Any]])
            ?? (data["clientModelConfigs"] as? [[String: Any]])
            ?? []
        var worst: [String: UsageWindow] = [:]
        var order: [String] = []
        for config in configs {
            let label = (config["label"] as? String) ?? ""
            let alias = (config["modelOrAlias"] as? [String: Any])?["model"] as? String ?? ""
            let name = "\(label) \(alias)".lowercased()
            guard let quota = config["quotaInfo"] as? [String: Any],
                  let pool = pool(forModel: name),
                  let remaining = remainingFraction(quota)
            else { continue }
            let window = UsageWindow(
                label: "limit (\(pool))",
                percent: (1 - remaining) * 100,
                resetsAt: epoch(quota["resetTime"]),
                model: pool
            )
            if let current = worst[pool] {
                if window.percent > current.percent { worst[pool] = window }
            } else {
                worst[pool] = window
                order.append(pool)
            }
        }
        return order.compactMap { worst[$0] }
    }

    /// The subscription tier, shortened to the badge style other providers
    /// use. `planInfo.planName` says "Pro" for Ultra accounts, so the tier
    /// name is preferred.
    static func plan(from data: [String: Any]) -> String? {
        guard let status = data["userStatus"] as? [String: Any] else { return nil }
        let tier = (status["userTier"] as? [String: Any])?["name"] as? String
        let planInfo = (status["planStatus"] as? [String: Any])?["planInfo"] as? [String: Any]
        return shortPlan(tier ?? planInfo?["planName"] as? String)
    }

    /// `loadCodeAssist`, used by the sign-in fallback: `paidTier.name` is
    /// the plan ("Antigravity Starter Quota" on free); `currentTier.name` is
    /// only the product name, so its id stands in.
    static func plan(fromCodeAssist data: [String: Any]) -> String? {
        if let paid = (data["paidTier"] as? [String: Any])?["name"] as? String {
            return shortPlan(paid)
        }
        let tier = (data["currentTier"] as? [String: Any])?["id"] as? String
        return tier?.contains("free") == true ? "FREE" : nil
    }

    private static func shortPlan(_ raw: String?) -> String? {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        let lower = name.lowercased()
        if lower.contains("ultra") { return "ULTRA" }
        if lower.contains("pro") { return "PRO" }
        if lower.contains("free") || lower.contains("starter") { return "FREE" }
        return name.split(separator: " ").last.map { $0.uppercased() }
    }

    static func groupName(_ displayName: String) -> String {
        let lower = displayName.lowercased()
        // A named model line ("Gemini 4 Argon") keeps its own name.
        if lower.contains("gemini"), !lower.contains(where: \.isNumber) { return "Gemini" }
        if lower.contains("claude") || lower.contains("gpt") { return "Claude/GPT" }
        return displayName
            .replacingOccurrences(of: " Models", with: "")
            .replacingOccurrences(of: " models", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func pool(forModel name: String) -> String? {
        if name.contains("tab_") || name.contains("lite") || name.contains("image") { return nil }
        if name.contains("gemini") { return "Gemini" }
        if name.contains("claude") || name.contains("gpt") || name.contains("oss") { return "Claude/GPT" }
        return nil
    }

    private static func bucketSeconds(_ id: String) -> Int? {
        let lower = id.lowercased()
        if lower.contains("5h") || lower.contains("five") || lower.contains("5-hour") { return fiveHours }
        if lower.contains("week") { return week }
        return nil
    }

    /// proto3 JSON omits zero, so an exhausted bucket arrives with its reset
    /// time and no fraction at all: that is 0 remaining, not unknown.
    private static func remainingFraction(_ raw: [String: Any]) -> Double? {
        let nested = raw["remaining"] as? [String: Any]
        let value = number(nested?["remainingFraction"])
            ?? number(raw["remainingFraction"])
            ?? (nested?["case"] as? String == "remainingFraction" ? number(nested?["value"]) : nil)
        if let value, value.isFinite { return min(1, max(0, value)) }
        return raw["resetTime"] is String ? 0 : nil
    }

    private static func number(_ raw: Any?) -> Double? {
        (raw as? NSNumber)?.doubleValue
    }

    private static func epoch(_ raw: Any?) -> Int? {
        if let seconds = raw as? NSNumber { return seconds.intValue }
        guard let value = raw as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return Int(date.timeIntervalSince1970) }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value).map { Int($0.timeIntervalSince1970) }
    }
}

/// Pure parsers for finding Antigravity's language server, kept apart from the
/// file reads and the `ps` and `lsof` calls so tests never need a running
/// Antigravity.
enum AntigravityServer {
    static let summaryPath = "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
    static let userStatusPath = "/exa.language_server_pb.LanguageServerService/GetUserStatus"
    static let modelConfigsPath = "/exa.language_server_pb.LanguageServerService/GetCommandModelConfigs"
    static let metadataBody: [String: Any] = [
        "metadata": [
            "ideName": "antigravity",
            "extensionName": "antigravity",
            "ideVersion": "unknown",
            "locale": "en",
        ],
    ]

    /// Data folders under `~/.gemini`: the app's, and the IDE's.
    static let appFolder = "antigravity"
    static let ideFolder = "antigravity-ide"

    /// While it runs, the language server writes its address to
    /// `~/.gemini/<data folder>/daemon/hub_<port>.json`: `httpPort`,
    /// `httpsPort` and `csrfToken`. The plain-HTTP port needs no certificate
    /// trust, which the Store edition cannot grant.
    static func daemonEndpoint(fromFile data: Data) -> (port: Int, token: String)? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let port = (root["httpPort"] as? NSNumber)?.intValue, (1...65535).contains(port),
              let token = root["csrfToken"] as? String, !token.isEmpty
        else { return nil }
        return (port, token)
    }

    /// Address files under `~/.gemini`, newest first: a server that crashed
    /// leaves its file behind, older than the live one's.
    static func daemonFiles(in gemini: URL) -> [URL] {
        let files = [appFolder, ideFolder].flatMap { folder -> [URL] in
            let daemon = gemini.appendingPathComponent(folder).appendingPathComponent("daemon")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: daemon.path)) ?? []
            return names
                .filter { $0.hasPrefix("hub_") && $0.hasSuffix(".json") }
                .map { daemon.appendingPathComponent($0) }
        }
        func modified(_ url: URL) -> Date {
            ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date) ?? .distantPast
        }
        return files.sorted { modified($0) > modified($1) }
    }

    #if !APP_STORE
    /// PIDs of language servers that belong to Antigravity (the app, the IDE,
    /// or the app renamed Gemini), from `ps -axww -o pid=,command=`. Other
    /// VS Code forks run a binary of the same name, hence the marker check.
    static func pids(in processList: String) -> [Int32] {
        processList.split(separator: "\n").compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let split = line.firstIndex(where: \Character.isWhitespace),
                  let pid = Int32(line[..<split])
            else { return nil }
            let command = String(line[split...]).trimmingCharacters(in: .whitespaces)
            let lower = command.lowercased()
            guard lower.range(
                of: #"(^|/)language[_-]server([_-][a-z0-9]+)*(\s|$)"#,
                options: .regularExpression
            ) != nil,
                lower.contains("antigravity") || lower.contains("/gemini.app/")
            else { return nil }
            return pid
        }
    }

    /// The CSRF token, from `ps eww -p <pid> -o command=`: the IDE passes it
    /// as `--csrf_token`, current app builds in the environment.
    static func csrfToken(inProcessListing listing: String) -> String? {
        if let match = listing.range(of: #"--csrf_token[=\s]+[^\s]+"#, options: .regularExpression) {
            let token = listing[match]
                .replacingOccurrences(of: #"^--csrf_token[=\s]+"#, with: "", options: .regularExpression)
            if !token.isEmpty { return token }
        }
        let prefix = "ANTIGRAVITY_SERVER_CSRF_TOKEN="
        return listing.split(whereSeparator: \Character.isWhitespace)
            .first { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Listening ports from `lsof -nP -iTCP -sTCP:LISTEN -a -p <pid>`, once
    /// each even when bound on both IPv4 and IPv6.
    static func ports(inLsof output: String) -> [Int] {
        var seen = Set<Int>()
        return output.split(separator: "\n").compactMap { line -> Int? in
            guard let match = line.range(of: #":(\d+) \(LISTEN\)"#, options: .regularExpression) else {
                return nil
            }
            let digits = line[match].dropFirst().prefix { $0.isNumber }
            guard let port = Int(digits), seen.insert(port).inserted else { return nil }
            return port
        }
    }
    #endif
}

#if !APP_STORE
/// The fallback for when Antigravity is closed. Its saved Google sign-in
/// mints an access token, and Google's quota service answers the same
/// summary the local server relays. Nothing is written back: the refresh
/// token is not rotated, so Antigravity's own sign-in stays valid.
enum AntigravitySignIn {
    static let keychainService = "gemini"
    static let keychainAccount = "antigravity"
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    /// The daily host: the production one reported a full quota on an
    /// account the app itself showed 8% into.
    static let codeAssistURL = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    static let summaryURL = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
    static let userAgent = "antigravity/hub/2.39.0 darwin/arm64"
    static let codeAssistBody: [String: Any] = [
        "metadata": ["ideType": "ANTIGRAVITY", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI"],
    ]

    /// Antigravity's own OAuth client. Its secret ships inside every copy of
    /// Antigravity and is read from there, matched by fingerprint, rather
    /// than copied into this repository.
    static let clientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    static let clientSecretSHA256 = "1d2f041093fd95aa8995a038c711d50a7960da09a505381c09a745d6ad0ecc60"
    static let binaryPaths = [
        "/Applications/Antigravity.app/Contents/Resources/bin/language_server",
        "/Applications/Antigravity IDE.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
        "/Applications/Antigravity IDE.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_x64",
        "/Applications/Gemini.app/Contents/Resources/bin/language_server",
    ]

    struct Token: Equatable {
        let accessToken: String?
        let refreshToken: String?
        let expiry: Date?

        func isFresh(at now: Date) -> Bool {
            guard accessToken != nil, let expiry else { return false }
            return expiry.timeIntervalSince(now) > 60
        }
    }

    /// The Keychain item go-keyring writes: `go-keyring-base64:` and a base64
    /// JSON object holding `token.{access_token, refresh_token, expiry}`.
    static func token(fromKeychainValue raw: String) -> Token? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "go-keyring-base64:"
        if value.hasPrefix(prefix) {
            guard let data = Data(base64Encoded: String(value.dropFirst(prefix.count))),
                  let decoded = String(data: data, encoding: .utf8)
            else { return nil }
            value = decoded
        }
        guard let root = (try? JSONSerialization.jsonObject(with: Data(value.utf8))) as? [String: Any] else {
            return nil
        }
        let token = (root["token"] as? [String: Any]) ?? root
        let access = nonEmpty(token["access_token"])
        let refresh = nonEmpty(token["refresh_token"])
        guard access != nil || refresh != nil else { return nil }
        return Token(accessToken: access, refreshToken: refresh, expiry: date(token["expiry"]))
    }

    /// Form-encoded refresh request. URLComponents leaves `+` alone, which a
    /// form decoder reads as a space, so it is escaped here.
    static func refreshForm(refreshToken: String, clientSecret: String) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        let fields = [
            ("client_id", clientID),
            ("client_secret", clientSecret),
            ("refresh_token", refreshToken),
            ("grant_type", "refresh_token"),
        ]
        let body = fields.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    static func project(fromCodeAssist data: [String: Any]) -> String? {
        if let id = nonEmpty(data["cloudaicompanionProject"]) { return id }
        return nonEmpty((data["cloudaicompanionProject"] as? [String: Any])?["id"])
    }

    /// The one `GOCSPX-` string in a binary whose SHA-256 is the expected one.
    static func clientSecret(in binary: Data) -> String? {
        let marker = Data("GOCSPX-".utf8)
        var start = binary.startIndex
        while let hit = binary.range(of: marker, in: start..<binary.endIndex) {
            let end = min(hit.lowerBound + 35, binary.endIndex)
            let candidate = binary[hit.lowerBound..<end]
            let digest = SHA256.hash(data: candidate).map { String(format: "%02x", $0) }.joined()
            if digest == clientSecretSHA256 { return String(data: candidate, encoding: .utf8) }
            start = hit.upperBound
        }
        return nil
    }

    private static func nonEmpty(_ raw: Any?) -> String? {
        guard let value = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        return value
    }

    /// Go writes RFC 3339 with up to nine fractional digits, which
    /// ISO8601DateFormatter refuses beyond three, so they are cut first.
    private static func date(_ raw: Any?) -> Date? {
        guard var value = raw as? String else { return nil }
        if let dot = value.firstIndex(of: "."),
           let zone = value[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            let fraction = value[value.index(after: dot)..<zone].prefix(3)
            value = String(value[..<dot]) + "." + fraction + String(value[zone...])
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = formatter.date(from: value) { return parsed }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

/// The language server serves HTTPS on 127.0.0.1 with a self-signed
/// certificate. Trust it there and nowhere else.
private final class LoopbackTrust: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == "127.0.0.1",
              let trust = challenge.protectionSpace.serverTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
#endif

extension Fetcher {
    static let antigravityID = "Antigravity"

    static func antigravityProvider() -> Provider {
        Provider(id: antigravityID, kind: "antigravity", name: "Antigravity")
    }

    /// The running app first, as it is what Antigravity itself shows; its
    /// saved sign-in when it is closed or does not answer. The Store edition
    /// has only the running app, found through the folder the user granted.
    static func fetchAntigravity() async -> Provider {
        #if APP_STORE
        return await fetchAntigravityGranted()
        #else
        let local = await fetchAntigravityLocal(servers: antigravityServers())
        if local.ok {
            // Switching accounts happens in the open app: the next fallback
            // must read the sign-in it saved, not the one kept from before.
            forgetAntigravitySignIn()
            return local
        }
        return await fetchAntigravitySignIn() ?? local
        #endif
    }

    #if APP_STORE
    static let antigravityChooseFolderMessage = "Choose the ~/.gemini folder in Settings"

    /// No `ps`, `lsof` or certificate override: the address file in the
    /// granted `~/.gemini` gives the port and token, and the server's plain
    /// HTTP listener on 127.0.0.1 answers.
    private static func fetchAntigravityGranted() async -> Provider {
        let servers: [AntigravityEndpoint]
        do {
            servers = try ProviderFolderAccess.shared.withFolder(for: .antigravity) { gemini in
                AntigravityServer.daemonFiles(in: gemini).compactMap { file in
                    guard let data = try? Data(contentsOf: file),
                          let found = AntigravityServer.daemonEndpoint(fromFile: data)
                    else { return nil }
                    return AntigravityEndpoint(scheme: "http", token: found.token, ports: [found.port])
                }
            }
        } catch {
            var provider = antigravityProvider()
            if case ProviderFolderAccess.AccessError.notSelected = error {
                provider.error = antigravityChooseFolderMessage
            } else {
                provider.error = error.localizedDescription
            }
            return provider
        }
        // Unlike a listed process, an address file outlives a crashed server.
        return await fetchAntigravityLocal(servers: servers, refusedMeansClosed: true)
    }
    #endif

    /// `refusedMeansClosed`: when every port refuses the connection, the
    /// servers are gone rather than stuck, so say Antigravity is not running
    /// instead of unreachable. A timeout still counts as unreachable, which
    /// keeps the one-minute retry.
    private static func fetchAntigravityLocal(
        servers: [AntigravityEndpoint],
        refusedMeansClosed: Bool = false
    ) async -> Provider {
        var provider = antigravityProvider()
        provider.error = AntigravityUsage.notRunningMessage
        guard !servers.isEmpty else { return provider }
        let closed = provider
        var everyPortRefused = true
        // Not logged in yet: a running server proves no account until it
        // hands back a quota, so a signed-out Antigravity stays hidden.
        provider.credentialSource = .antigravityApp
        provider.error = AntigravityUsage.notAnsweringMessage
        provider.unreachable = true

        // The app and the IDE can both be running, each with several
        // listeners: keep going until one of them has a quota.
        for server in servers {
            for port in server.ports {
                // Any HTTP answer marks the right port; a TLS or connection
                // error is one of the server's other listeners.
                let summary: (code: Int, json: [String: Any])
                do {
                    summary = try await antigravityPost(
                        AntigravityServer.summaryPath, body: ["forceRefresh": true],
                        server: server, port: port
                    )
                } catch {
                    if (error as? URLError)?.code != .cannotConnectToHost { everyPortRefused = false }
                    continue
                }
                everyPortRefused = false
                let status = try? await antigravityPost(
                    AntigravityServer.userStatusPath, body: AntigravityServer.metadataBody,
                    server: server, port: port
                )
                var windows = (200..<300).contains(summary.code) ? AntigravityUsage.summaryWindows(from: summary.json) : []
                if windows.isEmpty, let status, (200..<300).contains(status.code) {
                    windows = AntigravityUsage.modelWindows(from: status.json)
                }
                if windows.isEmpty,
                   let configs = try? await antigravityPost(
                       AntigravityServer.modelConfigsPath, body: AntigravityServer.metadataBody,
                       server: server, port: port
                   ), (200..<300).contains(configs.code) {
                    windows = AntigravityUsage.modelWindows(from: configs.json)
                }
                provider.unreachable = false
                guard !windows.isEmpty else {
                    provider.error = AntigravityUsage.emptyNote(for: summary.code)
                    continue
                }
                provider.plan = status.flatMap { AntigravityUsage.plan(from: $0.json) }
                provider.windows = windows
                provider.loggedIn = true
                provider.ok = true
                provider.error = nil
                return provider
            }
        }
        return refusedMeansClosed && everyPortRefused ? closed : provider
    }

    private struct AntigravityEndpoint {
        let scheme: String
        let token: String
        let ports: [Int]
    }

    #if APP_STORE
    private static let loopbackSession = URLSession(configuration: .ephemeral)
    #else
    private static let loopbackSession = URLSession(
        configuration: .ephemeral,
        delegate: LoopbackTrust(),
        delegateQueue: nil
    )
    #endif

    private static func antigravityPost(
        _ path: String,
        body: [String: Any],
        server: AntigravityEndpoint,
        port: Int
    ) async throws -> (code: Int, json: [String: Any]) {
        guard let url = URL(string: "\(server.scheme)://127.0.0.1:\(port)\(path)") else {
            throw URLError(.badURL)
        }
        return try await antigravityRequest(
            url, session: loopbackSession,
            headers: [
                "Content-Type": "application/json",
                "Connect-Protocol-Version": "1",
                "X-Codeium-Csrf-Token": server.token,
            ],
            body: try JSONSerialization.data(withJSONObject: body)
        )
    }

    /// A POST that hands back the status instead of throwing on it, as each
    /// caller reads a refusal differently.
    private static func antigravityRequest(
        _ url: URL,
        session: URLSession,
        headers: [String: String],
        body: Data
    ) async throws -> (code: Int, json: [String: Any]) {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (code, json)
    }

    #if !APP_STORE
    /// Nil when there is no saved sign-in, so the local reason stands.
    private static func fetchAntigravitySignIn() async -> Provider? {
        // Kept for the launch once read, so a one-time Allow is not asked
        // for on every refresh; forgotten when Google rejects it.
        guard let raw = grantedKeychainSecret(
            service: AntigravitySignIn.keychainService,
            account: AntigravitySignIn.keychainAccount
        ) else { return nil }
        guard let saved = AntigravitySignIn.token(fromKeychainValue: raw) else {
            // A damaged item is read again once Antigravity rewrites it.
            forgetAntigravitySignIn()
            return nil
        }

        var provider = antigravityProvider()
        provider.loggedIn = true
        provider.credentialSource = .antigravitySignIn
        do {
            let access = try await antigravityAccessToken(saved)
            let headers = [
                "Authorization": "Bearer \(access)",
                "Content-Type": "application/json",
                "User-Agent": AntigravitySignIn.userAgent,
            ]
            let assist = try await antigravityRequest(
                AntigravitySignIn.codeAssistURL, session: .shared, headers: headers,
                body: try JSONSerialization.data(withJSONObject: AntigravitySignIn.codeAssistBody)
            )
            guard (200..<300).contains(assist.code) else { throw HTTPStatus(code: assist.code) }
            let project = AntigravitySignIn.project(fromCodeAssist: assist.json)
            let summary = try await antigravityRequest(
                AntigravitySignIn.summaryURL, session: .shared, headers: headers,
                body: try JSONSerialization.data(withJSONObject: project.map { ["project": $0] } ?? [:])
            )
            guard (200..<300).contains(summary.code) else { throw HTTPStatus(code: summary.code) }
            provider.plan = AntigravityUsage.plan(fromCodeAssist: assist.json)
            provider.windows = AntigravityUsage.summaryWindows(from: summary.json)
            provider.ok = !provider.windows.isEmpty
            provider.error = provider.ok ? nil : "no limit data"
        } catch let error as AntigravitySignInError {
            if error == .expired { forgetAntigravitySignIn() }
            provider.error = error.message
        } catch let error as HTTPStatus {
            let rejected = error.code == 401 || error.code == 403
            if rejected { forgetAntigravitySignIn() }
            provider.error = rejected
                ? AntigravitySignInError.expired.message
                : note(for: error.code, refreshWith: "Antigravity")
            provider.unreachable = error.code >= 500
        } catch {
            provider.error = "unreachable — \(error.localizedDescription.prefix(60))"
            provider.unreachable = true
        }
        return provider
    }

    private static func forgetAntigravitySignIn() {
        forgetGrantedKeychainItem(
            service: AntigravitySignIn.keychainService,
            account: AntigravitySignIn.keychainAccount
        )
    }

    private enum AntigravitySignInError: Error {
        case expired, noClient
        var message: String {
            switch self {
            case .expired: return "Antigravity sign-in expired — open Antigravity and sign in"
            case .noClient: return AntigravityUsage.notRunningMessage
            }
        }
    }

    /// The saved access token while it lasts (Antigravity refreshes it every
    /// hour while running), otherwise one minted from the refresh token.
    private static func antigravityAccessToken(_ saved: AntigravitySignIn.Token) async throws -> String {
        if saved.isFresh(at: Date()), let access = saved.accessToken { return access }
        guard let refresh = saved.refreshToken else { throw AntigravitySignInError.expired }
        guard let secret = antigravityClientSecret() else { throw AntigravitySignInError.noClient }
        let answer = try await antigravityRequest(
            AntigravitySignIn.tokenURL, session: .shared,
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: AntigravitySignIn.refreshForm(refreshToken: refresh, clientSecret: secret)
        )
        if answer.code == 400 || answer.code == 401 { throw AntigravitySignInError.expired }
        guard (200..<300).contains(answer.code) else { throw HTTPStatus(code: answer.code) }
        guard let access = answer.json["access_token"] as? String, !access.isEmpty else {
            throw AntigravitySignInError.expired
        }
        return access
    }

    /// Read once per launch: the binary is a couple of hundred MB.
    private static let antigravitySecret = OSAllocatedUnfairLock<String?>(initialState: nil)

    private static func antigravityClientSecret() -> String? {
        if let secret = antigravitySecret.withLock({ $0 }) { return secret }
        for path in AntigravitySignIn.binaryPaths {
            guard let binary = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped),
                  let secret = AntigravitySignIn.clientSecret(in: binary)
            else { continue }
            antigravitySecret.withLock { $0 = secret }
            return secret
        }
        return nil
    }

    private static func antigravityServers() -> [AntigravityEndpoint] {
        guard let raw = runProcess(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axww", "-o", "pid=,command="],
            timeout: 5
        ), let list = String(data: raw, encoding: .utf8)
        else { return [] }

        return AntigravityServer.pids(in: list).compactMap { pid in
            guard let raw = runProcess(
                executableURL: URL(fileURLWithPath: "/bin/ps"),
                arguments: ["eww", "-p", String(pid), "-o", "command="],
                timeout: 5
            ), let listing = String(data: raw, encoding: .utf8),
                let token = AntigravityServer.csrfToken(inProcessListing: listing),
                let lsof = runProcess(
                    executableURL: URL(fileURLWithPath: "/usr/sbin/lsof"),
                    arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(pid)],
                    timeout: 5
                ), let output = String(data: lsof, encoding: .utf8)
            else { return nil }
            let ports = AntigravityServer.ports(inLsof: output)
            return ports.isEmpty ? nil : AntigravityEndpoint(scheme: "https", token: token, ports: ports)
        }
    }
    #endif
}
