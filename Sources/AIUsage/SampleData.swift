import Foundation

/// The reading Settings › Accounts › Show sample data puts on screen: one
/// realistic report for every supported service, so someone with none of them
/// set up (App Review, or a person trying the app first) can see what it does.
///
/// Built fresh, with resets relative to `now`, every time it is shown, so the
/// pace maths stays meaningful however long sample data stays on. The mix is
/// deliberate: most rows on pace, one amber pair ahead of it, and one red row
/// near its limit, so the warning colours and the "worst" summary have
/// something to speak for. Ported from `scripts/sample-usage.py`.
enum SampleData {
    static func report(now: Date = Date()) -> Report {
        let start = Int(now.timeIntervalSince1970)
        let hour = 3600, day = 86_400

        func window(
            _ label: String, length: Int, left: Int, percent: Double,
            spent: Double? = nil, budget: Double? = nil, model: String? = nil
        ) -> UsageWindow {
            UsageWindow(
                label: label, percent: percent, resetsAt: start + left, windowSeconds: length,
                spentUSD: spent, budgetUSD: budget, model: model
            )
        }

        func provider(
            id: String, kind: String, name: String, plan: String,
            profilePath: String? = nil, windows: [UsageWindow]
        ) -> Provider {
            var provider = Provider(id: id, kind: kind, name: name, profilePath: profilePath)
            provider.ok = true
            provider.loggedIn = true
            provider.plan = plan
            provider.windows = windows
            return provider
        }

        var codex = provider(
            id: CodexProfile.defaultID, kind: "codex", name: "Codex", plan: "pro",
            profilePath: CodexProfile.defaultNormalizedPath,
            windows: [
                window("5h", length: 5 * hour, left: 3 * hour, percent: 31),
                window("week", length: 7 * day, left: 5 * day, percent: 24),
                window("week (Spark)", length: 7 * day, left: 5 * day, percent: 9,
                       model: ModelLimitMigration.codexSpark),
            ]
        )
        codex.resetCredits = ResetCredits(available: 2, usableNow: 0)

        return Report(providers: [
            provider(
                id: ClaudeProfile.defaultKeychainService, kind: "claude", name: "Claude", plan: "max",
                profilePath: ClaudeProfile.defaultNormalizedPath,
                windows: [
                    window("5h", length: 5 * hour, left: 2 * hour, percent: 52),
                    window("week", length: 7 * day, left: 3 * day, percent: 49),
                ]
            ),
            codex,
            provider(
                id: Fetcher.cursorID, kind: "cursor", name: "Cursor", plan: "PRO",
                windows: [
                    window("month", length: 30 * day, left: 12 * day, percent: 72, spent: 14.40, budget: 20),
                ]
            ),
            provider(
                id: Fetcher.antigravityID, kind: "antigravity", name: "Antigravity", plan: "PRO",
                windows: [
                    window("5h (Gemini)", length: 5 * hour, left: 2 * hour, percent: 91, model: "Gemini"),
                    window("week (Gemini)", length: 7 * day, left: 4 * day, percent: 38, model: "Gemini"),
                    window("5h (Claude/GPT)", length: 5 * hour, left: 2 * hour, percent: 18, model: "Claude/GPT"),
                ]
            ),
            provider(
                id: Fetcher.openCodeGoID, kind: "opencode-go", name: "OpenCode", plan: "GO",
                windows: [
                    window("5h", length: 5 * hour, left: 3 * hour, percent: 47),
                    window("week", length: 7 * day, left: 4 * day, percent: 22),
                    window("month", length: 30 * day, left: 20 * day, percent: 28),
                ]
            ),
            provider(
                id: Fetcher.openRouterID, kind: "openrouter", name: "OpenRouter",
                plan: OpenRouterBudget.plan(200),
                windows: [
                    window("day", length: day, left: 9 * hour, percent: 51, spent: 3.30, budget: 200 / 31),
                    window("month", length: 31 * day, left: 14 * day, percent: 46, spent: 92.40, budget: 200),
                ]
            ),
        ], date: now)
    }
}
