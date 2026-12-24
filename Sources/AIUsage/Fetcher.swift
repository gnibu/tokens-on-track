import Darwin
import Foundation
import CoreFoundation
import os

/// Reads provider credentials already stored on this Mac, plus keys the user
/// explicitly saved in the app's Keychain items. Nothing is written back to a
/// provider-owned store and no token is ever logged.
enum Fetcher {
    static let keychainService = "Claude Code-credentials"
    static let claudeUsageURL = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!
    static let claudeProfileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!
    static let claudeMessagesURL = URL(string: "https://api.anthropic.com/v1/messages")!
    static let claudeUserAgent = "claude-cli/2.1.308 (external, cli)"
    static let codexUsageURL = URL(string: "https://chatgpt.com/backend-api/codex/usage")!
    static let codexResetConsumeURL = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume")!
    static let openCodeGoUsageURL = URL(string: "https://opencode.ai/zen/go/v1/usage")!
    static let openRouterUsageURL = URL(string: "https://openrouter.ai/api/v1/key")!
    static let cursorUsageSummaryURL = URL(string: "https://cursor.com/api/usage-summary")!
    static let cursorTeamSpendURL = URL(string: "https://api.cursor.com/teams/spend")!
    static let codexUserAgent = "codex_cli_rs/0.56.0 (Mac OS 26.4.0; arm64) Terminal"

    static let timeout: TimeInterval = 20

    static let codexID = CodexProfile.defaultID
    static let openCodeGoID = "OpenCode Go"
    static let openRouterID = "OpenRouter"
    static let cursorID = "Cursor"

    /// Poll targets in display order: Claude profiles, Codex profiles, then
    /// providers which still have one credential source.
    static func pollTargetIDs(
        claudeTargets: [ClaudeProfile.Entry],
        codexTargets: [CodexProfile.Entry]
    ) -> [String] {
        claudeTargets.map(\.id) + codexTargets.map(\.id) + [openCodeGoID, openRouterID, cursorID, antigravityID]
    }

    /// Fetch every target id, concurrently. A target left out is one the caller
    /// has decided is not due yet.
    static func fetch(
        ids: [String],
        claudeTargets: [ClaudeProfile.Entry],
        claudeLabels: [String: String] = [:],
        codexTargets: [CodexProfile.Entry],
        codexLabels: [String: String] = [:],
        openRouterMonthlyBudget: Double?,
        cursorMonthlyBudget: Double?
    ) async -> [Provider] {
        let claudeByID = Dictionary(uniqueKeysWithValues: claudeTargets.map { ($0.id, $0) })
        let codexByID = Dictionary(uniqueKeysWithValues: codexTargets.map { ($0.id, $0) })
        return await withTaskGroup(of: Provider.self) { group in
            for id in ids {
                group.addTask {
                    if let entry = claudeByID[id] {
                        return await fetchClaude(
                            entry: entry,
                            customLabel: claudeLabels[entry.id]
                        )
                    }
                    if let entry = codexByID[id] {
                        return await fetchCodex(
                            entry: entry,
                            customLabel: codexLabels[entry.id]
                        )
                    }
                    switch id {
                    case openCodeGoID:
                        return await fetchOpenCodeGo()
                    case openRouterID:
                        return await fetchOpenRouter(monthlyBudget: openRouterMonthlyBudget)
                    case cursorID:
                        return await fetchCursor(monthlyBudget: cursorMonthlyBudget)
                    case antigravityID:
                        return await fetchAntigravity()
                    default:
                        return Provider(id: id, kind: id.lowercased(), name: id)
                    }
                }
            }
            var providers: [Provider] = []
            for await provider in group { providers.append(provider) }
            return providers
        }
    }

    /// Reads the Keychain once per profile, so callers keep this off the main
    /// actor. `loggedInPaths` is every profile with a token, for the caller to
    /// remember; duplicates of another profile's token are not polled.
    static func claudePollTargets(
        context: ClaudePollingContext = .init()
    ) -> (targets: [ClaudeProfile.Entry], loggedInPaths: [String]) {
        let catalog = ClaudeProfile.catalog(
            configuredPaths: context.configuredPaths,
            rememberedPaths: context.rememberedPaths,
            discoveredPaths: context.discoveredPaths,
            ignoredPaths: context.ignoredPaths
        )
        var oauthCache: [String: ClaudeProfile.OAuthSnapshot?] = [:]
        func oauth(_ entry: ClaudeProfile.Entry) -> ClaudeProfile.OAuthSnapshot? {
            if let hit = oauthCache[entry.keychainService] { return hit }
            // A saved setup token replaces the login, so its Keychain item is not read.
            let snapshot = ClaudeSetupTokenKeychain.read(account: entry.id)
                .map { ClaudeProfile.OAuthSnapshot(accessToken: $0, subscriptionType: nil, expiresAtMs: nil) }
                ?? claudeLogin(service: entry.keychainService).flatMap(ClaudeProfile.parseOAuth)
            oauthCache[entry.keychainService] = snapshot
            return snapshot
        }
        let loggedIn = catalog.filter { oauth($0) != nil }
        var pollable = ClaudeProfile.collapseDuplicateTokens(loggedIn, oauth: { service in
            if let hit = oauthCache[service] { return hit }
            let snapshot = claudeLogin(service: service).flatMap(ClaudeProfile.parseOAuth)
            oauthCache[service] = snapshot
            return snapshot
        })
        let seen = Set(pollable.map(\.normalizedPath))
        let loggedInPaths = Set(loggedIn.map(\.normalizedPath))
        for entry in catalog {
            let path = entry.normalizedPath
            if path == ClaudeProfile.defaultNormalizedPath,
               !seen.contains(path), !loggedInPaths.contains(path) {
                pollable.insert(entry, at: 0)
            } else if context.configuredPaths.contains(path),
                      !seen.contains(path), !loggedInPaths.contains(path) {
                pollable.append(entry)
            }
        }
        return (pollable, loggedIn.map(\.normalizedPath))
    }

    /// Resolve readable Codex homes and collapse profiles which contain the
    /// same access token. Explicitly configured profiles remain as error rows
    /// even before auth.json appears, matching Claude profile behavior.
    static func codexPollTargets(
        context: CodexPollingContext = .init()
    ) -> (targets: [CodexProfile.Entry], loggedInPaths: [String]) {
        let catalog = CodexProfile.catalog(
            configuredPaths: context.configuredPaths,
            rememberedPaths: context.rememberedPaths,
            discoveredPaths: context.discoveredPaths,
            ignoredPaths: context.ignoredPaths
        )
        var authCache: [String: CodexProfile.AuthSnapshot?] = [:]
        func auth(_ entry: CodexProfile.Entry) -> CodexProfile.AuthSnapshot? {
            if let hit = authCache[entry.id] { return hit }
            let snapshot = codexAuthData(entry: entry).flatMap(CodexProfile.parseAuth)
            authCache[entry.id] = snapshot
            return snapshot
        }
        let loggedIn = catalog.filter { auth($0) != nil }
        var pollable = CodexProfile.collapseDuplicateTokens(loggedIn, auth: auth)
        let seen = Set(pollable.map(\.normalizedPath))
        let loggedInPaths = Set(loggedIn.map(\.normalizedPath))
        for entry in catalog {
            let path = entry.normalizedPath
            if path == CodexProfile.defaultNormalizedPath,
               !seen.contains(path), !loggedInPaths.contains(path) {
                pollable.insert(entry, at: 0)
            } else if context.configuredPaths.contains(path),
                      !seen.contains(path), !loggedInPaths.contains(path) {
                pollable.append(entry)
            }
        }
        return (pollable, loggedIn.map(\.normalizedPath))
    }

    // ----------------------------------------------------------------- //
    // Claude Code
    // ----------------------------------------------------------------- //

    static func fetchClaude(entry: ClaudeProfile.Entry, customLabel: String?) async -> Provider {
        let label = ClaudeProfile.defaultLabel(
            subscriptionType: nil,
            customLabel: customLabel,
            profilePath: entry.normalizedPath
        )
        var provider = Provider(
            id: entry.keychainService,
            kind: "claude",
            name: label,
            profilePath: entry.normalizedPath
        )

        if let token = ClaudeSetupTokenKeychain.read(account: entry.id) {
            return await fetchClaude(setupToken: token, into: provider)
        }

        guard let blob = claudeLogin(service: entry.keychainService) else {
            provider.error = "keychain unavailable"
            return provider
        }
        guard let oauth = ClaudeProfile.parseOAuth(from: blob) else {
            provider.error = "not logged in"
            return provider
        }
        provider.loggedIn = true
        provider.plan = oauth.subscriptionType
        provider.name = ClaudeProfile.defaultLabel(
            subscriptionType: oauth.subscriptionType,
            customLabel: customLabel,
            profilePath: entry.normalizedPath
        )

        let data: [String: Any]
        do {
            data = try await getJSONRetrying(claudeUsageURL, headers: claudeHeaders(oauth.accessToken))
        } catch let error as HTTPStatus {
            provider.error = claudeNote(for: error.code, profilePath: entry.normalizedPath)
            provider.staleToken = error.code == 401
            return provider
        } catch {
            provider.error = "unreachable — \(error.localizedDescription.prefix(60))"
            provider.unreachable = true
            return provider
        }

        provider.windows = claudeWindows(data)
        provider.resetCredits = claudeResetCredits(data["cedar_ember"])
        provider.ok = !provider.windows.isEmpty
        if !provider.ok { provider.error = "no limit data" }
        return provider
    }

    /// A setup token may only send messages, so a short Haiku message stands in
    /// for the usage call: the limits come back in the reply's headers. Never
    /// retried, because every attempt that lands counts against the account.
    private static func fetchClaude(setupToken: String, into provider: Provider) async -> Provider {
        var request = URLRequest(url: claudeMessagesURL, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(setupToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Tokens on Track", forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            // claude-haiku-5-5 answered a setup token with a bare 429 and no limits.
            "model": "claude-haiku-4-5",
            "max_tokens": 10,
            "messages": [["role": "user", "content": "hi"]],
        ] as [String: Any])

        var provider = provider
        provider.loggedIn = true
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                provider.error = "no limit data"
                return provider
            }
            return claudeSetupTokenReading(
                status: http.statusCode,
                header: { http.value(forHTTPHeaderField: $0) },
                refusal: (json(data)?["error"] as? [String: Any])?["message"] as? String,
                into: provider
            )
        } catch {
            provider.error = "unreachable — \(error.localizedDescription.prefix(60))"
            provider.unreachable = claudeMessageNeverSent(error)
            return provider
        }
    }

    /// The minute-long retry is free only when the message never left. A timeout
    /// or dropped connection may follow a message that already counted as usage.
    static func claudeMessageNeverSent(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(code)
    }

    /// A 429 still carries the limits, and a full window is the reading most
    /// worth showing. A rejected token stays rejected, so it is not `staleToken`.
    static func claudeSetupTokenReading(
        status: Int,
        header: (String) -> String?,
        refusal: String? = nil,
        into provider: Provider
    ) -> Provider {
        var provider = provider
        provider.windows = claudeWindows(rateLimitHeader: header)
        provider.ok = !provider.windows.isEmpty
        if provider.ok { return provider }
        switch status {
        case 200..<300: provider.error = "no limit data"
        case 401: provider.error = "setup token rejected — create a new one with claude setup-token"
        default:
            provider.error = refusal.map { "http \(status): \($0.prefix(160))" }
                ?? note(for: status, refreshWith: "claude")
        }
        return provider
    }

    /// Utilization arrives as a 0–1 fraction and the reset as epoch seconds.
    static func claudeWindows(rateLimitHeader header: (String) -> String?) -> [UsageWindow] {
        [("5h", "5h", 5 * 3600), ("7d", "week", 7 * 86_400)].compactMap { key, label, length in
            let prefix = "anthropic-ratelimit-unified-\(key)"
            guard let raw = header("\(prefix)-utilization"),
                  let fraction = Double(raw), fraction.isFinite, fraction >= 0
            else { return nil }
            let reset = header("\(prefix)-reset").flatMap(Double.init).flatMap(Int.init(exactly:))
            return UsageWindow(label: label, percent: fraction * 100, resetsAt: reset, windowSeconds: length)
        }
    }

    private static func claudeHeaders(_ token: String) -> [String: String] {
        ["Authorization": "Bearer \(token)", "anthropic-beta": "oauth-2025-04-20",
         "User-Agent": claudeUserAgent, "Accept": "application/json"]
    }

    /// The optional block comes from the same account response as the windows.
    /// Expired, future, paused and malformed grants never become spendable.
    static func claudeResetCredits(_ raw: Any?, now: Date = Date()) -> ResetCredits? {
        guard let block = raw as? [String: Any],
              let eligible = jsonBool(block["eligible"]),
              let records = block["grants"] as? [[String: Any]], records.count <= 200
        else { return nil }
        guard eligible else { return ResetCredits(available: 0, usableNow: 0, claudeGrants: []) }
        var seen = Set<String>()
        let grants = records.compactMap { record -> ClaudeResetGrant? in
            guard let id = record["id"] as? String,
                  !id.isEmpty, id.count <= 200,
                  id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil,
                  seen.insert(id).inserted,
                  let remaining = jsonCount(record["resets_left"]),
                  let total = jsonCount(record["resets_total"]), remaining <= total,
                  let paused = jsonBool(record["paused"]), !paused,
                  let usable = jsonBool(record["usable_now"]),
                  let clears = record["clears"] as? [String], !clears.isEmpty
            else { return nil }
            func timestamp(_ key: String) -> Int? {
                epoch(fromISO: record[key] as? String)
            }
            for key in ["starts_at", "ends_at"] {
                if let value = record[key], !(value is NSNull), timestamp(key) == nil { return nil }
            }
            let grant = ClaudeResetGrant(id: id, remaining: remaining, usable: usable,
                startsAt: timestamp("starts_at"), endsAt: timestamp("ends_at"), clears: clears)
            return grant.isActive(at: now) ? grant : nil
        }
        let credits = ResetCredits(available: 0, usableNow: 0, claudeGrants: grants).current(at: now)
        return credits.available <= 50 ? credits : nil
    }

    private static func jsonBool(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func jsonCount(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, (0...50).contains(number.doubleValue),
              number.doubleValue.rounded() == number.doubleValue else { return nil }
        return number.intValue
    }

    /// Re-read the grant before spending it, using this profile's same bearer
    /// for usage, organization lookup and redemption. Never choose a different
    /// grant from the one the user confirmed. Retries reuse the request UUID.
    static func redeemClaudeResetCredit(entry: ClaudeProfile.Entry, grantID: String) async -> ResetRedemption {
        guard let blob = claudeLogin(service: entry.keychainService),
              let oauth = ClaudeProfile.parseOAuth(from: blob)
        else { return .failed("Claude login not readable") }
        var headers = claudeHeaders(oauth.accessToken)
        do {
            let usage = try await getJSONRetrying(claudeUsageURL, headers: headers)
            guard let grant = claudeResetCredits(usage["cedar_ember"])?.claudeGrants?
                .first(where: { $0.id == grantID && $0.usable })
            else { return .failed("this Claude reset is no longer usable; refresh and try again") }
            let profile = try await getJSONRetrying(claudeProfileURL, headers: headers)
            guard let organization = profile["organization"] as? [String: Any],
                  let id = organization["uuid"] as? String, UUID(uuidString: id) != nil
            else { return .failed("Claude organization unavailable") }
            let url = URL(string: "https://api.anthropic.com/api/organizations/\(id)/reset_rate_limits")!
            headers["Content-Type"] = "application/json"
            let response = try await requestJSONRetrying(url, method: "POST", headers: headers,
                body: ["program": "cedar_ember", "grant_id": grant.id,
                       "request_id": UUID().uuidString.lowercased()])
            return claudeRedemption(response)
        } catch let error as HTTPStatus {
            return .failed(error.code == 401 ? "token expired, run Claude Code once" : "HTTP \(error.code)")
        } catch {
            return .failed(String(error.localizedDescription.prefix(60)))
        }
    }

    static func claudeRedemption(_ response: [String: Any]) -> ResetRedemption {
        switch response["result"] as? String {
        case "reset": return .reset(windows: (response["cleared"] as? [String])?.count ?? 0)
        case "already_used": return .alreadyRedeemed
        case "not_limited": return .nothingToReset
        case "cooldown": return .failed("Claude asks you to wait before using another reset")
        case "ineligible", "unavailable": return .failed("this reset is unavailable; check Claude Settings → Usage")
        default: return .failed("unexpected answer from Claude; refresh before trying again")
        }
    }

    static func claudeNote(for code: Int, profilePath: String) -> String {
        switch code {
        case 401:
            if profilePath == ClaudeProfile.defaultNormalizedPath {
                return note(for: code, refreshWith: "claude")
            }
            return "stored token went stale — run Claude Code with CLAUDE_CONFIG_DIR=\(profilePath)"
        default:
            return note(for: code, refreshWith: "claude")
        }
    }

    #if !APP_STORE
    static func discoveredClaudeConfigDirs() -> [String] {
        guard let raw = runProcess(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid=,command="],
            timeout: 2
        ), let list = String(data: raw, encoding: .utf8)
        else { return [] }

        var seen = Set<String>()
        var paths: [String] = []
        // Newest first: a session just started with CLAUDE_CONFIG_DIR is the
        // one worth finding, and long-lived ones were caught on earlier scans.
        for pid in ClaudeCredential.claudePIDs(in: list).suffix(8).reversed() {
            guard let raw = runProcess(
                executableURL: URL(fileURLWithPath: "/bin/ps"),
                arguments: ["eww", "-p", String(pid), "-o", "command="],
                timeout: 2
            ), let environment = String(data: raw, encoding: .utf8),
                  let path = ClaudeCredential.configDir(inProcessEnvironment: environment),
                  seen.insert(path).inserted
            else { continue }
            paths.append(path)
        }
        return paths
    }
    #else
    static func discoveredClaudeConfigDirs() -> [String] { [] }
    #endif

    /// Turn Claude's current structured `limits` list into ordinary windows.
    /// Model names and future groups come from the response rather than a list
    /// in the app. The two legacy blocks fill any base rows omitted by an older
    /// or partially rolled-out response.
    static func claudeWindows(_ data: [String: Any]) -> [UsageWindow] {
        var windows: [UsageWindow] = []
        var baseGroups = Set<String>()
        var seen = Set<String>()

        for limit in (data["limits"] as? [[String: Any]]) ?? [] {
            guard let percent = (limit["percent"] as? NSNumber)?.doubleValue,
                  percent.isFinite,
                  let rawGroup = (limit["group"] as? String) ?? (limit["kind"] as? String)
            else { continue }

            let group = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !group.isEmpty else { continue }
            let descriptor = claudeGroup(group)
            let model = claudeModelName(limit["scope"])
            let unique = group + "\u{1}" + (model?.lowercased() ?? "")
            guard seen.insert(unique).inserted else { continue }
            if model == nil { baseGroups.insert(group) }

            windows.append(UsageWindow(
                label: descriptor.label + (model.map { " (\($0))" } ?? ""),
                percent: percent,
                resetsAt: epoch(fromISO: limit["resets_at"] as? String),
                windowSeconds: descriptor.seconds,
                model: model
            ))
        }

        // These fields are still present today and keep the app compatible
        // with older responses. They are only fallbacks, never duplicate rows.
        for (key, group, label, length) in [
            ("five_hour", "session", "5h", 5 * 3600),
            ("seven_day", "weekly", "week", 7 * 86400),
        ] where !baseGroups.contains(group) {
            guard let block = data[key] as? [String: Any],
                  let percent = (block["utilization"] as? NSNumber)?.doubleValue,
                  percent.isFinite
            else { continue }
            windows.append(UsageWindow(
                label: label,
                percent: percent,
                resetsAt: epoch(fromISO: block["resets_at"] as? String),
                windowSeconds: length
            ))
        }

        // Shortest first, with an overall row immediately before its scoped
        // peers. Swift's sort is not stable, so retain response order as the
        // final tie-breaker.
        return windows.enumerated().sorted { lhs, rhs in
            let left = (lhs.element.windowSeconds ?? Int.max, lhs.element.model == nil ? 0 : 1, lhs.offset)
            let right = (rhs.element.windowSeconds ?? Int.max, rhs.element.model == nil ? 0 : 1, rhs.offset)
            return left < right
        }.map(\.element)
    }

    private static func claudeGroup(_ group: String) -> (label: String, seconds: Int?) {
        switch group {
        case "session": return ("5h", 5 * 3600)
        case "daily": return ("day", 86_400)
        case "weekly": return ("week", 7 * 86_400)
        case "monthly": return ("month", nil)
        case "yearly", "annual": return ("year", nil)
        default:
            return (group.replacingOccurrences(of: "_", with: " "), nil)
        }
    }

    private static func claudeModelName(_ rawScope: Any?) -> String? {
        guard let scope = rawScope as? [String: Any],
              let model = scope["model"] as? [String: Any]
        else { return nil }
        let raw = (model["display_name"] as? String) ?? (model["id"] as? String)
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        return name
    }

    // ----------------------------------------------------------------- //
    // Codex
    // ----------------------------------------------------------------- //

    static func fetchCodex(entry: CodexProfile.Entry, customLabel: String?) async -> Provider {
        let initialLabel = CodexProfile.defaultLabel(
            planType: nil,
            customLabel: customLabel,
            profilePath: entry.normalizedPath
        )
        var provider = Provider(
            id: entry.providerID,
            kind: "codex",
            name: initialLabel,
            profilePath: entry.normalizedPath
        )

        guard let raw = codexAuthData(entry: entry),
              let auth = CodexProfile.parseAuth(raw)
        else {
            #if APP_STORE
            provider.error = CodexAccountAccess.shared.isSelected(entry.normalizedPath)
                ? "Cannot read Codex login — run codex, or choose its folder again in Settings"
                : "Choose this Codex profile folder in Settings"
            #else
            provider.error = "not logged in"
            #endif
            return provider
        }
        provider.loggedIn = true

        let headers = [
            "Authorization": "Bearer \(auth.accessToken)",
            "chatgpt-account-id": auth.accountID,
            "originator": "codex_cli_rs",
            "User-Agent": codexUserAgent,
            "Accept": "application/json",
        ]

        let data: [String: Any]
        do {
            // The edge in front of chatgpt.com occasionally answers 403 to an
            // otherwise valid request; the retry inside covers that.
            data = try await getJSONRetrying(codexUsageURL, headers: headers)
        } catch let error as HTTPStatus {
            provider.error = codexNote(for: error.code, profilePath: entry.normalizedPath)
            provider.staleToken = error.code == 401
            return provider
        } catch {
            provider.error = "unreachable — \(error.localizedDescription.prefix(60))"
            provider.unreachable = true
            return provider
        }

        provider.plan = data["plan_type"] as? String
        provider.name = CodexProfile.defaultLabel(
            planType: provider.plan,
            customLabel: customLabel,
            profilePath: entry.normalizedPath
        )
        provider.windows += codexWindows(data["rate_limit"])
        provider.windows += codexAdditionalWindows(data["additional_rate_limits"])
        provider.resetCredits = codexResetCredits(data["rate_limit_reset_credits"])

        provider.ok = !provider.windows.isEmpty
        if !provider.ok { provider.error = "no limit data" }
        return provider
    }

    static func codexNote(for code: Int, profilePath: String) -> String {
        if code == 401, profilePath != CodexProfile.defaultNormalizedPath {
            return "stored token went stale — run Codex with CODEX_HOME=\(profilePath)"
        }
        return note(for: code, refreshWith: "codex")
    }

    #if !APP_STORE
    static func discoveredCodexHomes() -> [String] {
        guard let raw = runProcess(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid=,command="],
            timeout: 2
        ), let list = String(data: raw, encoding: .utf8)
        else { return [] }

        var seen = Set<String>()
        var paths: [String] = []
        for pid in CodexCredential.codexPIDs(in: list).suffix(8).reversed() {
            guard let raw = runProcess(
                executableURL: URL(fileURLWithPath: "/bin/ps"),
                arguments: ["eww", "-p", String(pid), "-o", "command="],
                timeout: 2
            ), let environment = String(data: raw, encoding: .utf8),
                  let path = CodexCredential.home(inProcessEnvironment: environment),
                  seen.insert(path).inserted
            else { continue }
            paths.append(path)
        }
        return paths
    }
    #else
    static func discoveredCodexHomes() -> [String] { [] }
    #endif

    /// `rate_limit_reset_credits` from the usage response. An account without
    /// the feature omits the block, which stays nil rather than "0 credits".
    static func codexResetCredits(_ raw: Any?) -> ResetCredits? {
        guard let block = raw as? [String: Any],
              let available = (block["available_count"] as? NSNumber)?.intValue
        else { return nil }
        let usable = (block["applicable_available_count"] as? NSNumber)?.intValue ?? available
        return ResetCredits(available: max(0, available), usableNow: max(0, min(usable, available)))
    }

    enum ResetRedemption: Equatable {
        /// `windows` is how many limit windows the provider cleared.
        case reset(windows: Int)
        case nothingToReset
        case noCredit
        case alreadyRedeemed
        case failed(String)

        var message: String {
            switch self {
            case .reset:
                return "Reset used — eligible limits have been restored."
            case .nothingToReset: return "Nothing to reset right now; the credit was kept."
            case .noCredit: return "No reset credit left on this account."
            case .alreadyRedeemed: return "That reset was already used."
            case .failed(let reason): return "Couldn't use a reset — \(reason)."
            }
        }
    }

    /// Spend one Codex reset credit, the same call Codex's own "Redeem reset"
    /// makes. The request id makes the one retry inside safe: the backend
    /// treats a repeat of the same id as the same redemption.
    static func redeemCodexResetCredit(entry: CodexProfile.Entry) async -> ResetRedemption {
        guard let raw = codexAuthData(entry: entry),
              let auth = CodexProfile.parseAuth(raw)
        else { return .failed("Codex login not readable") }

        let response: [String: Any]
        do {
            response = try await requestJSONRetrying(
                codexResetConsumeURL,
                method: "POST",
                headers: [
                    "Authorization": "Bearer \(auth.accessToken)",
                    "chatgpt-account-id": auth.accountID,
                    "originator": "codex_cli_rs",
                    "User-Agent": codexUserAgent,
                    "Accept": "application/json",
                    "Content-Type": "application/json",
                ],
                body: ["redeem_request_id": UUID().uuidString.lowercased()]
            )
        } catch let error as HTTPStatus {
            return .failed(error.code == 401 ? "token expired, run codex once" : "HTTP \(error.code)")
        } catch {
            return .failed(String(error.localizedDescription.prefix(60)))
        }
        return codexRedemption(response)
    }

    static func codexRedemption(_ response: [String: Any]) -> ResetRedemption {
        switch response["code"] as? String {
        case "reset":
            return .reset(windows: (response["windows_reset"] as? NSNumber)?.intValue ?? 0)
        case "nothing_to_reset": return .nothingToReset
        case "no_credit": return .noCredit
        case "already_redeemed": return .alreadyRedeemed
        case let other: return .failed("unexpected answer \(other ?? "none")")
        }
    }

    /// Turn one Codex rate_limit block into rows, shortest window first.
    /// Parse every named model bucket Codex sends. Unknown names are kept in
    /// structured metadata while the final name segment keeps labels compact.
    static func codexAdditionalWindows(_ raw: Any?) -> [UsageWindow] {
        guard let limits = raw as? [[String: Any]] else { return [] }
        return limits.flatMap { extra -> [UsageWindow] in
            guard let rawName = extra["limit_name"] as? String else { return [] }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return [] }
            return codexWindows(extra["rate_limit"], model: name)
        }
    }

    private static func codexWindows(_ limits: Any?, model: String? = nil) -> [UsageWindow] {
        guard let limits = limits as? [String: Any] else { return [] }
        var out: [UsageWindow] = []
        for key in ["primary_window", "secondary_window"] {
            guard let block = limits[key] as? [String: Any],
                  let percent = (block["used_percent"] as? NSNumber)?.doubleValue,
                  percent.isFinite
            else { continue }
            let length = (block["limit_window_seconds"] as? NSNumber)?.intValue
            let baseLabel = windowLabel(length)
            let label = model.map {
                "\(baseLabel) (\(ScopedModelLimit.displayName(provider: "Codex", model: $0)))"
            } ?? baseLabel
            out.append(UsageWindow(
                label: label,
                percent: percent,
                resetsAt: (block["reset_at"] as? NSNumber)?.intValue,
                windowSeconds: length,
                model: model
            ))
        }
        return out.sorted { ($0.windowSeconds ?? 0) < ($1.windowSeconds ?? 0) }
    }

    // ----------------------------------------------------------------- //
    // OpenCode Go
    // ----------------------------------------------------------------- //

    static func openCodeGoProvider() -> Provider {
        var provider = Provider(
            id: openCodeGoID,
            kind: "opencode-go",
            name: "OpenCode"
        )
        provider.plan = "GO"
        return provider
    }

    static func fetchOpenCodeGo() async -> Provider {
        let candidates = openCodeGoCandidates()
        let hasManualKey = candidates.contains(where: \.authoritative)
        var provider = openCodeGoProvider()
        provider.loggedIn = OpenCodeGoUsage.shouldShowProvider(
            hasManualKey: hasManualKey,
            hasUsage: false
        )
        guard !candidates.isEmpty else {
            provider.error = OpenCodeGoUsage.notConnectedMessage
            return provider
        }

        var response: [String: Any]?
        for candidate in candidates {
            provider.credentialSource = candidate.source
            do {
                response = try await getJSONRetrying(openCodeGoUsageURL, headers: [
                    "Authorization": "Bearer \(candidate.key)",
                    "Accept": "application/json",
                    "User-Agent": "Tokens-on-Track",
                ])
                break
            } catch let error as HTTPStatus
                where (error.code == 401 || error.code == 403) && !candidate.authoritative {
                continue
            } catch let error as HTTPStatus {
                provider.error = openCodeGoNote(for: error.code, manual: candidate.authoritative)
                return provider
            } catch {
                provider.error = "unreachable — \(error.localizedDescription.prefix(60))"
                provider.unreachable = true
                return provider
            }
        }

        guard let response else {
            provider.error = "stored key was rejected"
            return provider
        }
        provider.windows = OpenCodeGoUsage.windows(from: response)
        provider.loggedIn = OpenCodeGoUsage.shouldShowProvider(
            hasManualKey: hasManualKey,
            hasUsage: !provider.windows.isEmpty
        )
        guard !provider.windows.isEmpty else {
            provider.error = "no limit data"
            return provider
        }
        provider.ok = true
        return provider
    }

    private static func openCodeGoCandidates() -> [OpenCodeGoCredential.Candidate] {
        var candidates: [OpenCodeGoCredential.Candidate] = []
        if let key = OpenCodeGoKeychain.read() {
            candidates.append(.init(key: key, source: .keychain, authoritative: true))
        }
        #if APP_STORE
        candidates += (try? ProviderFolderAccess.shared.withFolder(for: .opencode) {
            OpenCodeGoCredential.candidates(in: $0)
        }) ?? []
        #else
        candidates += OpenCodeGoCredential.candidates(in: ProviderFolder.opencode.suggestedURL)
        let environment = ProcessInfo.processInfo.environment
        for name in ["OPENCODE_GO_API_KEY", "OPENCODE_API_KEY"] {
            if let key = environment[name], !key.isEmpty {
                candidates.append(.init(key: key, source: .environment, authoritative: false))
            }
        }
        candidates += conductorOpenCodeGoKeys().map {
            .init(key: $0, source: .conductor, authoritative: false)
        }
        #endif

        var seen = Set<String>()
        return candidates.filter { seen.insert($0.key).inserted }
    }

    #if !APP_STORE
    private static func conductorOpenCodeGoKeys() -> [String] {
        guard let raw = runProcess(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid=,command="],
            timeout: 5
        ), let list = String(data: raw, encoding: .utf8)
        else { return [] }

        return OpenRouterCredential.conductorPIDs(in: list).compactMap { pid in
            guard let raw = runProcess(
                executableURL: URL(fileURLWithPath: "/bin/ps"),
                arguments: ["eww", "-p", String(pid), "-o", "command="],
                timeout: 5
            ), let environment = String(data: raw, encoding: .utf8)
            else { return nil }
            return OpenCodeGoCredential.key(inProcessEnvironment: environment)
        }
    }
    #endif

    private static func openCodeGoNote(for code: Int, manual: Bool) -> String {
        switch code {
        case 401, 403: return manual ? "key rejected — update it in Settings" : "stored key was rejected"
        case 429: return "rate limited — the reading will catch up"
        case 500...599: return "the service is not answering (http \(code))"
        default: return "http \(code)"
        }
    }

    // ----------------------------------------------------------------- //
    // OpenRouter
    // ----------------------------------------------------------------- //

    static func fetchOpenRouter(monthlyBudget: Double?) async -> Provider {
        var provider = Provider(name: "OpenRouter")
        let candidates = openRouterCandidates()
        guard !candidates.isEmpty else {
            provider.error = OpenRouterBudget.notConnectedMessage
            return provider
        }
        provider.loggedIn = true

        var response: [String: Any]?
        for candidate in candidates {
            provider.credentialSource = candidate.source
            do {
                response = try await getJSONRetrying(openRouterUsageURL, headers: [
                    "Authorization": "Bearer \(candidate.key)",
                    "Accept": "application/json",
                    "User-Agent": "Tokens-on-Track",
                ])
                break
            } catch let error as HTTPStatus where error.code == 401 && !candidate.authoritative {
                // A stale automatically-discovered credential should not mask a
                // later live one, particularly with several Conductor agents.
                continue
            } catch let error as HTTPStatus {
                provider.error = openRouterNote(for: error.code, manual: candidate.authoritative)
                return provider
            } catch {
                provider.error = "unreachable — \(error.localizedDescription.prefix(60))"
                provider.unreachable = true
                return provider
            }
        }

        guard let data = response?["data"] as? [String: Any] else {
            provider.error = "stored key was rejected"
            return provider
        }

        // A response without the spend counters cannot be turned into a reading.
        // Defaulting them to zero would draw a healthy 0% out of a malformed
        // payload, so the absence is an error rather than a value.
        guard let daily = (data["usage_daily"] as? NSNumber)?.doubleValue,
              let monthly = (data["usage_monthly"] as? NSNumber)?.doubleValue
        else {
            provider.error = "no spend data"
            return provider
        }

        guard let budget = monthlyBudget, budget.isFinite, budget > 0 else {
            provider.windows = OpenRouterBudget.unbudgetedWindows(
                dailySpend: daily,
                monthlySpend: monthly
            )
            provider.error = OpenRouterBudget.missingBudgetMessage
            return provider
        }

        provider.plan = OpenRouterBudget.plan(budget)
        provider.windows = OpenRouterBudget.windows(
            dailySpend: daily,
            monthlySpend: monthly,
            monthlyBudget: budget
        )
        provider.ok = true
        return provider
    }

    private static func openRouterCandidates() -> [OpenRouterCredential.Candidate] {
        var candidates: [OpenRouterCredential.Candidate] = []
        if let key = OpenRouterKeychain.read() {
            candidates.append(.init(key: key, source: .keychain, authoritative: true))
        }
        #if !APP_STORE
        if let raw = FileManager.default.contents(atPath: OpenRouterCredential.openCodeAuthPath),
           let key = OpenRouterCredential.key(inOpenCodeAuth: raw) {
            candidates.append(.init(key: key, source: .openCode, authoritative: false))
        }
        if let key = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"], !key.isEmpty {
            candidates.append(.init(key: key, source: .environment, authoritative: false))
        }
        candidates += conductorOpenRouterKeys().map {
            .init(key: $0, source: .conductor, authoritative: false)
        }
        #endif

        var seen = Set<String>()
        return candidates.filter { seen.insert($0.key).inserted }
    }

    /// Conductor injects provider keys into its managed OpenCode child rather
    /// than OpenCode's normal auth file. There is no public credential API, so
    /// this same-user process lookup is intentionally a last, transient resort.
    #if !APP_STORE
    private static func conductorOpenRouterKeys() -> [String] {
        guard let raw = runProcess(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid=,command="],
            timeout: 5
        ), let list = String(data: raw, encoding: .utf8)
        else { return [] }

        return OpenRouterCredential.conductorPIDs(in: list).compactMap { pid in
            guard let raw = runProcess(
                executableURL: URL(fileURLWithPath: "/bin/ps"),
                arguments: ["eww", "-p", String(pid), "-o", "command="],
                timeout: 5
            ), let environment = String(data: raw, encoding: .utf8)
            else { return nil }
            return OpenRouterCredential.key(inProcessEnvironment: environment)
        }
    }

    #endif

    private static func openRouterNote(for code: Int, manual: Bool) -> String {
        switch code {
        case 401: return manual ? "key rejected — update it in Settings" : "stored key was rejected"
        case 429: return "rate limited — the reading will catch up"
        case 500...599: return "the service is not answering (http \(code))"
        default: return "http \(code)"
        }
    }

    // ----------------------------------------------------------------- //
    // Cursor
    // ----------------------------------------------------------------- //

    static func fetchCursor(monthlyBudget: Double?) async -> Provider {
        var provider = Provider(name: "Cursor")
        var lastError: String?
        var fallback: Provider?
        var seen = Set<String>()
        for source in [cursorCandidates, cursorAppKeychainCandidates, conductorKeychainCandidates] {
            for candidate in source() where seen.insert(candidate.secret).inserted {
                provider.loggedIn = true
                provider.credentialSource = candidate.source
                if candidate.isAPIKey {
                    let result = await fetchCursorAdmin(candidate: candidate, monthlyBudget: monthlyBudget)
                    if result.skipToNext {
                        lastError = result.provider.error ?? lastError
                        if result.provider.ok { fallback = result.provider }
                        continue
                    }
                    return result.provider
                }
                if let session = candidate.session {
                    let result = await fetchCursorSession(session, source: candidate.source)
                    if result.provider.staleToken { forgetGrantedKeychainSecret(candidate.secret) }
                    if result.skipToNext {
                        lastError = result.provider.error ?? lastError
                        if result.provider.ok { fallback = result.provider }
                        continue
                    }
                    return result.provider
                }
                if candidate.authoritative {
                    provider.error = "key rejected — update it in Settings"
                    return provider
                }
            }
        }

        guard !seen.isEmpty else {
            provider.error = CursorBudget.notConnectedMessage
            return provider
        }
        if let fallback { return fallback }
        provider.error = lastError ?? "stored key was rejected"
        return provider
    }

    private struct CursorAttempt {
        let provider: Provider
        let skipToNext: Bool
    }

    private static func fetchCursorAdmin(
        candidate: CursorCredential.Candidate,
        monthlyBudget: Double?
    ) async -> CursorAttempt {
        var provider = Provider(name: "Cursor")
        provider.loggedIn = true
        provider.credentialSource = candidate.source
        let auth = basicAuth(user: candidate.secret, password: "")
        let data: [String: Any]
        do {
            data = try await requestJSONRetrying(
                cursorTeamSpendURL,
                method: "POST",
                headers: [
                    "Authorization": auth,
                    "Accept": "application/json",
                    "Content-Type": "application/json",
                    "User-Agent": "Tokens-on-Track",
                ],
                body: ["page": 1, "pageSize": 100]
            )
        } catch let error as HTTPStatus {
            if error.code == 401 || error.code == 403 {
                provider.error = candidate.authoritative
                    ? CursorBudget.userKeyMessage
                    : "stored key was rejected"
                // A personal user/agent key is valid and still cannot read
                // usage. Keep looking for a dashboard session.
                return CursorAttempt(provider: provider, skipToNext: true)
            }
            provider.error = cursorNote(for: error.code, manual: candidate.authoritative)
            if error.code >= 500 { provider.unreachable = true }
            return CursorAttempt(provider: provider, skipToNext: false)
        } catch {
            provider.error = "unreachable — \(error.localizedDescription.prefix(60))"
            provider.unreachable = true
            return CursorAttempt(provider: provider, skipToNext: false)
        }

        let members = (data["teamMemberSpend"] as? [[String: Any]]) ?? []
        guard let spend = CursorBudget.spend(fromTeamMembers: members) else {
            provider.error = "no spend data"
            return CursorAttempt(provider: provider, skipToNext: false)
        }

        CursorBudget.applyAdminSpend(
            spend.spent,
            providerLimit: spend.limit,
            monthlyBudget: monthlyBudget,
            to: &provider
        )
        return CursorAttempt(provider: provider, skipToNext: false)
    }

    private static func fetchCursorSession(
        _ session: CursorCredential.Session,
        source: OpenRouterCredential.Source
    ) async -> CursorAttempt {
        var provider = Provider(name: "Cursor")
        provider.loggedIn = true
        provider.credentialSource = source
        let data: [String: Any]
        do {
            data = try await requestJSONRetrying(
                cursorUsageSummaryURL,
                headers: [
                    "Cookie": "WorkosCursorSessionToken=\(session.cookie)",
                    "Accept": "application/json",
                    "Origin": "https://cursor.com",
                    "Referer": "https://cursor.com/dashboard",
                    "User-Agent": "Tokens-on-Track",
                ]
            )
        } catch let error as HTTPStatus {
            if error.code == 401 {
                provider.error = source == .keychain
                    ? "key rejected — update it in Settings"
                    : "stored token went stale — open Cursor once"
                provider.staleToken = source != .keychain
                return CursorAttempt(provider: provider, skipToNext: source != .keychain)
            }
            provider.error = cursorNote(for: error.code, manual: source == .keychain)
            if error.code >= 500 { provider.unreachable = true }
            return CursorAttempt(provider: provider, skipToNext: false)
        } catch {
            provider.error = "unreachable — \(error.localizedDescription.prefix(60))"
            provider.unreachable = true
            return CursorAttempt(provider: provider, skipToNext: false)
        }

        provider.windows = CursorBudget.windows(fromSummary: data)
        provider.plan = CursorBudget.plan(data["membershipType"] as? String)
        provider.ok = !provider.windows.isEmpty
        if !provider.ok { provider.error = "no limit data" }
        // A leftover free login can answer 200 with an empty quota next to a
        // live Pro session. Keep looking unless this was the key the user saved.
        if provider.ok, CursorBudget.isPlaceholderSummary(data), source != .keychain {
            return CursorAttempt(provider: provider, skipToNext: true)
        }
        return CursorAttempt(provider: provider, skipToNext: false)
    }

    private static func cursorCandidates() -> [CursorCredential.Candidate] {
        var candidates: [CursorCredential.Candidate] = []
        if let key = CursorKeychain.read() {
            candidates.append(.init(secret: key, source: .keychain, authoritative: true))
        }
        #if !APP_STORE
        if let key = ProcessInfo.processInfo.environment["CURSOR_API_KEY"], !key.isEmpty {
            candidates.append(.init(secret: key, source: .environment, authoritative: false))
        }
        if let key = ProcessInfo.processInfo.environment["CURSOR_SESSION_TOKEN"], !key.isEmpty {
            candidates.append(.init(secret: key, source: .environment, authoritative: false))
        }
        #endif
        if let jwt = cursorStateToken() {
            candidates.append(.init(secret: jwt, source: .cursorApp, authoritative: false))
        }
        #if !APP_STORE
        candidates += conductorCursorKeys().map {
            .init(secret: $0, source: .conductor, authoritative: false)
        }
        #endif
        return candidates
    }

    /// Other apps' Keychain items raise a macOS prompt, so each is read only
    /// once every silent source, and the item before it, has been tried.
    private static func cursorAppKeychainCandidates() -> [CursorCredential.Candidate] {
        #if APP_STORE
        return []
        #else
        return grantedKeychainSecret(service: CursorCredential.accessTokenService)
            .map { [.init(secret: $0, source: .cursorApp, authoritative: false)] } ?? []
        #endif
    }

    private static func conductorKeychainCandidates() -> [CursorCredential.Candidate] {
        #if APP_STORE
        return []
        #else
        return grantedKeychainSecret(
            service: CursorCredential.conductorSettingsService,
            account: CursorCredential.conductorAPIKeyAccount
        ).map { [.init(secret: $0, source: .conductor, authoritative: false)] } ?? []
        #endif
    }

    /// Secrets macOS handed over from another app's Keychain item, kept for the
    /// launch so a one-time Allow is not asked for again on every poll. Not for
    /// Claude: Claude Code rotates its token in place.
    private static let grantedKeychainSecrets = OSAllocatedUnfairLock(initialState: [String: String]())

    static func grantedKeychainSecret(
        service: String,
        account: String? = nil,
        security: URL = URL(fileURLWithPath: "/usr/bin/security")
    ) -> String? {
        let item = "\(service)|\(account ?? "")"
        if let secret = grantedKeychainSecrets.withLock({ $0[item] }) { return secret }
        guard let secret = keychainSecret(service: service, account: account, security: security)
            .flatMap({ String(data: $0, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) }),
              !secret.isEmpty
        else { return nil }
        grantedKeychainSecrets.withLock { $0[item] = secret }
        return secret
    }

    /// A kept secret Cursor called stale is read from its item again next time.
    static func forgetGrantedKeychainSecret(_ secret: String) {
        grantedKeychainSecrets.withLock { $0 = $0.filter { $0.value != secret } }
    }

    /// An item whose kept copy may be out of date is read from it again next time.
    static func forgetGrantedKeychainItem(service: String, account: String? = nil) {
        grantedKeychainSecrets.withLock { $0["\(service)|\(account ?? "")"] = nil }
    }

    private static func codexAuthData(entry: CodexProfile.Entry) -> Data? {
        #if APP_STORE
        return try? CodexAccountAccess.shared.authData(for: entry)
        #else
        return FileManager.default.contents(atPath: entry.authPath)
        #endif
    }

    private static func cursorStateToken() -> String? {
        #if APP_STORE
        return try? ProviderFolderAccess.shared.withFile(for: .cursor) { cursorStateToken(at: $0.path) }
        #else
        return cursorStateToken(at: CursorCredential.stateDBPath)
        #endif
    }

    private static func cursorStateToken(at path: String) -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        guard let raw = runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [
                "-readonly",
                "-batch",
                path,
                "SELECT value FROM ItemTable WHERE key = '\(CursorCredential.accessTokenKey)';",
            ],
            timeout: 5
        ), let token = String(data: raw, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty
        else { return nil }
        return token
    }

    #if !APP_STORE
    private static func conductorCursorKeys() -> [String] {
        guard let raw = runProcess(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid=,command="],
            timeout: 5
        ), let list = String(data: raw, encoding: .utf8)
        else { return [] }

        return CursorCredential.conductorPIDs(in: list).compactMap { pid in
            guard let raw = runProcess(
                executableURL: URL(fileURLWithPath: "/bin/ps"),
                arguments: ["eww", "-p", String(pid), "-o", "command="],
                timeout: 5
            ), let environment = String(data: raw, encoding: .utf8)
            else { return nil }
            return CursorCredential.key(inProcessEnvironment: environment)
        }
    }

    #endif

    private static func cursorNote(for code: Int, manual: Bool) -> String {
        switch code {
        case 401: return manual ? "key rejected — update it in Settings" : "stored key was rejected"
        case 403: return CursorBudget.userKeyMessage
        case 429: return "rate limited — the reading will catch up"
        case 500...599: return "the service is not answering (http \(code))"
        default: return "http \(code)"
        }
    }

    private static func basicAuth(user: String, password: String) -> String {
        let blob = Data("\(user):\(password)".utf8).base64EncodedString()
        return "Basic \(blob)"
    }

    // ----------------------------------------------------------------- //
    // plumbing
    // ----------------------------------------------------------------- //

    struct HTTPStatus: Error {
        let code: Int
    }

    /// When a provider's already-stored token expires, read from the local
    /// credential without a network call. Nil for a provider whose credential
    /// is a plain key with no expiry (OpenRouter) or cannot be read.
    ///
    /// The store uses this, not the API, to decide when a token-rejected
    /// provider is worth polling again: a 401 lasts until the CLI writes a new
    /// token, and the only local sign that has happened is the expiry moving.
    static func localTokenExpiry(
        _ providerID: String,
        codexTargets: [CodexProfile.Entry] = []
    ) -> Double? {
        if providerID == ClaudeProfile.defaultKeychainService
            || providerID.hasPrefix(ClaudeProfile.keychainPrefix) {
            guard let blob = claudeLogin(service: providerID),
                  let oauth = ClaudeProfile.parseOAuth(from: blob),
                  let ms = oauth.expiresAtMs
            else { return nil }
            return ms / 1000  // stored in milliseconds
        }
        if providerID == codexID || providerID.hasPrefix(CodexProfile.idPrefix) {
            let entry = codexTargets.first { $0.id == providerID } ?? (providerID == codexID
                ? CodexProfile.Entry(
                    normalizedPath: CodexProfile.defaultNormalizedPath,
                    providerID: CodexProfile.defaultID,
                    source: .default,
                    preferenceRank: 2
                )
                : nil)
            guard let entry,
                  let raw = codexAuthData(entry: entry),
                  let auth = CodexProfile.parseAuth(raw)
            else { return nil }
            return jwtExpiry(auth.accessToken)
        }
        switch providerID {
        case cursorID:
            if let saved = CursorKeychain.read(), let jwt = CursorCredential.session(from: saved)?.jwt {
                return jwtExpiry(jwt)
            }
            if let jwt = cursorStateToken() { return jwtExpiry(jwt) }
            #if !APP_STORE
            if let jwt = keychainSecret(service: CursorCredential.accessTokenService)
                .flatMap({ String(data: $0, encoding: .utf8) })
            {
                return jwtExpiry(jwt)
            }
            #endif
            return nil
        default:
            return nil
        }
    }

    /// The `exp` claim (epoch seconds) from a JWT's payload, read without
    /// verifying the signature — enough to see whether the token has expired.
    static func jwtExpiry(_ token: String) -> Double? {
        (jwtPayload(token)?["exp"] as? NSNumber)?.doubleValue
    }

    /// Claims from a JWT payload, unverified. Used to read expiry and the
    /// session `sub` Cursor's dashboard cookie is built from.
    static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload.append("=") }
        guard let data = Data(base64Encoded: payload) else { return nil }
        return json(data)
    }

    /// What to tell the reader about a failed poll.
    ///
    /// A 401 is not a sign-out: both CLIs keep a refresh token and mint a new
    /// access token when they next run, so the copy we read from their store
    /// simply goes stale — overnight, typically. Saying "expired, log in again"
    /// there was wrong as well as alarming; running the CLI once is the fix.
    static func note(for code: Int, refreshWith command: String) -> String {
        switch code {
        case 401: return "stored token went stale — run \(command) once"
        case 429: return "rate limited — the reading will catch up"
        case 500...599: return "the service is not answering (http \(code))"
        default: return "http \(code)"
        }
    }

    /// One retry, two seconds later, on a failure a second attempt can plausibly
    /// clear: a dropped connection, a 5xx, a throttle, or the 403 the chatgpt.com
    /// edge sometimes answers with. A 401 is not retried — the stored token will
    /// not have changed by then; only the CLI running again fixes that.
    private static func getJSONRetrying(
        _ url: URL,
        headers: [String: String]
    ) async throws -> [String: Any] {
        try await requestJSONRetrying(url, method: "GET", headers: headers, body: nil)
    }

    private static func requestJSONRetrying(
        _ url: URL,
        method: String = "GET",
        headers: [String: String],
        body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        let payload = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        do {
            return try await requestJSON(url, method: method, headers: headers, body: payload)
        } catch {
            guard retryable(error) else { throw error }
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return try await requestJSON(url, method: method, headers: headers, body: payload)
        }
    }

    private static func retryable(_ error: Error) -> Bool {
        guard let status = error as? HTTPStatus else { return true }
        return status.code == 403 || status.code == 429 || status.code >= 500
    }

    private static func requestJSON(
        _ url: URL,
        method: String,
        headers: [String: String],
        body: Data?
    ) async throws -> [String: Any] {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        // URLSession otherwise owns the Cookie header and will drop one we set.
        request.httpShouldHandleCookies = false
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
            throw HTTPStatus(code: status)
        }
        return json(data) ?? [:]
    }

    private static func json(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Shelled out rather than done through SecItemCopyMatching, which keeps
    /// the app out of the keychain-entitlement business and reuses the consent
    /// the item's ACL already grants `security`. macOS asks the first time.
    static func keychainSecret(
        service: String,
        account: String? = nil,
        security: URL = URL(fileURLWithPath: "/usr/bin/security")
    ) -> Data? {
        guard let result = keychainRead(service: service, account: account, security: security),
              result.status == 0 else { return nil }
        return result.output
    }

    /// Claude Code files its login under the macOS user. Another item can share
    /// the service name (one under "unknown" holding only MCP sign-ins, say) and
    /// a lookup by service alone may return that one, so the user's comes first.
    /// Only a missing item falls back: after a Deny or an unanswered prompt, a
    /// second lookup would raise the same prompt again.
    static func claudeLogin(
        service: String,
        user: String = NSUserName(),
        security: URL = URL(fileURLWithPath: "/usr/bin/security")
    ) -> Data? {
        // A Deny remembered from before lookups named the user still holds.
        if deniedKeychainItems.withLock({ $0.contains("\(service)|") }) { return nil }
        let own = keychainRead(service: service, account: user, security: security)
        if own?.status == keychainItemNotFound {
            return keychainSecret(service: service, security: security)
        }
        return own?.status == 0 ? own?.output : nil
    }

    /// Nil when the item was denied before, or the prompt went unanswered.
    private static func keychainRead(
        service: String,
        account: String?,
        security: URL
    ) -> (status: Int32, output: Data)? {
        let item = "\(service)|\(account ?? "")"
        if deniedKeychainItems.withLock({ $0.contains(item) }) { return nil }
        var arguments = ["find-generic-password", "-s", service]
        if let account { arguments += ["-a", account] }
        arguments.append("-w")
        guard let result = runProcessStatus(
            executableURL: security,
            arguments: arguments,
            timeout: 15
        ) else { return nil }
        if isKeychainDenial(result.status) {
            deniedKeychainItems.withLock {
                $0.insert(item)
                UserDefaults.standard.set(Array($0), forKey: deniedKeychainKey)
            }
        }
        return result
    }

    /// Items the user refused, kept across launches so the prompt is never
    /// raised again on its own. Settings → Keychain → Ask again clears them.
    private static let deniedKeychainKey = "deniedKeychainItems"
    private static let deniedKeychainItems = OSAllocatedUnfairLock(
        initialState: Set(UserDefaults.standard.stringArray(forKey: deniedKeychainKey) ?? [])
    )

    static var hasKeychainDenials: Bool {
        deniedKeychainItems.withLock { !$0.isEmpty }
    }

    static func forgetKeychainDenials() {
        deniedKeychainItems.withLock {
            $0.removeAll()
            UserDefaults.standard.removeObject(forKey: deniedKeychainKey)
        }
    }

    /// errSecItemNotFound (-25300), as `security` exits with it.
    private static let keychainItemNotFound: Int32 = 44

    /// `security` exits with the low byte of the OSStatus: errSecAuthFailed
    /// (-25293, the Deny button) gives 51, errSecUserCanceled (-128) gives 128.
    static func isKeychainDenial(_ status: Int32) -> Bool {
        status == 51 || status == 128
    }

    /// Run a small helper process without allowing an unanswered system prompt
    /// to hold the provider refresh open forever.
    static func runProcess(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) -> Data? {
        guard let result = runProcessStatus(
            executableURL: executableURL,
            arguments: arguments,
            timeout: timeout
        ), result.status == 0 else { return nil }
        return result.output
    }

    /// Like `runProcess`, but keeps the exit status. Nil when the process could
    /// not start or was killed at the timeout.
    static func runProcessStatus(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) -> (status: Int32, output: Data)? {
        let task = Process()
        task.executableURL = executableURL
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in finished.signal() }

        do {
            try task.run()
        } catch {
            return nil
        }

        // Drain while it runs: a full `ps` listing is several hundred KB, and
        // a child blocked on a full 64 KB pipe would never exit.
        let output = OSAllocatedUnfairLock(initialState: Data())
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            output.withLock { $0 = data }
            drained.signal()
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            if task.isRunning {
                task.terminate()
            }
            if finished.wait(timeout: .now() + 1) == .timedOut, task.isRunning {
                Darwin.kill(task.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 1)
            }
            return nil
        }

        // A grandchild still holding the pipe open must not hang the refresh.
        guard drained.wait(timeout: .now() + 1) == .success else { return nil }
        return (task.terminationStatus, output.withLock { $0 })
    }

    private static func epoch(fromISO value: String?) -> Int? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return Int(date.timeIntervalSince1970) }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: value) { return Int(date.timeIntervalSince1970) }
        return nil
    }

    private static func windowLabel(_ seconds: Int?) -> String {
        guard let seconds, seconds > 0 else { return "limit" }
        if seconds >= 7 * 86400 { return "week" }
        if seconds >= 86400 { return "\(seconds / 86400)d" }
        return "\(seconds / 3600)h"
    }
}
