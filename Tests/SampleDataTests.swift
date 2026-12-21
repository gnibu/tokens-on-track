import Foundation

/// Show sample data is the demo mode App Review is pointed at. These pin what
/// it promises: every service on screen, a readable mix of colours, and the
/// user's real reading and cache left exactly as they were.
@MainActor
enum SampleDataTests {
    static func run() {
        // First, so the environment it sets is in place for anything after.
        #if !APP_STORE
        testToggleSwapsReadingWithoutTouchingTheCache()
        #endif
        testSampleCoversEveryService()
        testSampleShowsEveryColour()
    }

    private static func testSampleCoversEveryService() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let report = SampleData.report(now: now)
        let kinds = Set(report.providers.map(\.kind))
        check(kinds == ["claude", "codex", "cursor", "antigravity", "opencode-go", "openrouter"],
              "Sample data must show every supported service, got \(kinds.sorted())")
        check(report.displayProviders().count == report.providers.count,
              "Every sample provider must be drawn: logged in and not hidden by default")
        check(report.providers.allSatisfy { $0.ok && !$0.stale && $0.hasVisibleReading && $0.error == nil },
              "Sample providers must read as healthy, not as outages")
        check(!report.hasNoReading && !report.needsFastRetry, "Sample data must not trigger the retry notices")
        check(report.updatedAt == Int(now.timeIntervalSince1970), "Sample data must be stamped with the time it was built")
        for provider in report.providers {
            for window in provider.windows {
                guard let resetsAt = window.resetsAt, let length = window.windowSeconds else {
                    fail("\(provider.name) \(window.label) needs a reset and a length for its pace mark")
                }
                let left = resetsAt - Int(now.timeIntervalSince1970)
                check(left > 0 && left < length, "\(provider.name) \(window.label) must reset inside its window, after now")
            }
        }
        let later = SampleData.report(now: now.addingTimeInterval(3 * 86_400))
        check(later.providers[0].windows[0].resetsAt == report.providers[0].windows[0].resetsAt! + 3 * 86_400,
              "Resets must be relative to when the sample is built, so it never goes stale")
    }

    private static func testSampleShowsEveryColour() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let report = SampleData.report(now: now)
        let timing = Pace.Timing(now: now)
        let tiers = Set(report.providers.flatMap(\.windows).map { Pace.severity($0, timing: timing).tier })
        check(tiers == [0, 1, 2], "Sample data must show on-pace, ahead-of-pace and near-limit rows, got \(tiers.sorted())")
        let worst = report.busiestWindows(limit: 1, timing: timing).first
        check(worst.map { Pace.severity($0.window, timing: timing).tier } == 2,
              "The menu bar must lead with the sample's red row, so the warning is visible at a glance")
    }

    #if !APP_STORE
    private static func testToggleSwapsReadingWithoutTouchingTheCache() {
        let preferences = Preferences.shared
        preferences.showSampleData = false
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tot-sample-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Frozen: the shared store must never poll the test machine's accounts.
        setenv("AI_USAGE_DIR", directory.path, 1)
        setenv("AI_USAGE_FROZEN", "1", 1)

        var real = Provider(id: ClaudeProfile.defaultKeychainService, kind: "claude", name: "Claude")
        real.profilePath = ClaudeProfile.defaultNormalizedPath
        real.ok = true
        real.loggedIn = true
        real.windows = [UsageWindow(label: "5h", percent: 12, resetsAt: 2_000_003_600, windowSeconds: 18_000)]
        // A real outage the user dismissed: sample data must not forget that.
        var down = Provider(id: CodexProfile.defaultID, kind: "codex", name: "Codex")
        down.profilePath = CodexProfile.defaultNormalizedPath
        down.loggedIn = true
        down.error = "token expired"
        // A cost-backed reading, so a budget edit has something real to change.
        var router = Provider(name: "OpenRouter")
        router.ok = true
        router.loggedIn = true
        router.windows = OpenRouterBudget.windows(dailySpend: 2, monthlySpend: 30, monthlyBudget: 100)
        let cached = Report(providers: [real, down, router], date: Date(timeIntervalSince1970: 2_000_000_000))
        // Always a change from what the test binary's defaults may hold from an
        // earlier failed run.
        let budget = preferences.openRouterMonthlyBudget
        let launchBudget = (budget ?? 0) + 100
        preferences.openRouterMonthlyBudget = launchBudget
        defer { preferences.openRouterMonthlyBudget = budget }
        OutageDismissals.shared.dismiss(down)
        defer { OutageDismissals.shared.reconcile(providers: []) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(cached).write(to: UsageStore.cacheURL)
        } catch {
            fail("could not write the fixture cache: \(error)")
        }
        let cacheBytes = try? Data(contentsOf: UsageStore.cacheURL)

        let store = UsageStore(readsKeychain: false)
        // Launch re-applies the saved budget, so compare with what it shows.
        guard let start = store.report, start.providers.map(\.id) == cached.providers.map(\.id),
              !store.showsSampleData
        else { fail("The store must start on the real cached reading") }

        preferences.showSampleData = true
        check(store.showsSampleData, "Turning the switch on must show sample data at once")
        check(store.report?.providers.count == 6, "Sample data must replace the real reading on every surface")
        check(store.accountsReport == start, "Settings › Accounts must keep describing the real accounts")
        check(store.statusTooltip.hasPrefix(UsageStore.sampleDataLabel), "The menu bar tooltip must say it is sample data")

        var redemption: Fetcher.ResetRedemption?
        Task { redemption = await store.redeemResetCredit(providerID: CodexProfile.defaultID) }
        let deadline = Date().addingTimeInterval(5)
        while redemption == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard case .failed(let reason)? = redemption, reason.contains("sample data") else {
            fail("Sample data must never spend a real reset credit, got \(String(describing: redemption))")
        }

        let edited = launchBudget + 7
        preferences.openRouterMonthlyBudget = edited
        check(store.report?.providers.first { $0.kind == "openrouter" }?.plan == "$200/mo",
              "A budget edit must not rewrite the sample")
        check((try? Data(contentsOf: UsageStore.cacheURL)) == cacheBytes,
              "Sample data must never be written over the real usage.json")

        preferences.showSampleData = false
        check(!store.showsSampleData, "Turning the switch off must leave sample data at once")
        check(store.report?.providers.filter { $0.kind != "openrouter" } == start.providers.filter { $0.kind != "openrouter" },
              "Turning the switch off must bring the real reading straight back, untouched")
        check(store.report?.providers.first { $0.kind == "openrouter" }?.plan == OpenRouterBudget.plan(edited),
              "A budget edited while sample data was on must apply to the real reading")
        check(store.accountsReport == store.report, "Off, Settings and the surfaces must read the same report")
        check(!store.statusTooltip.contains(UsageStore.sampleDataLabel), "The sample label must go with the sample")
        check(OutageDismissals.shared.isDismissed(down), "A dismissed real warning must stay dismissed across sample data")
        check((try? Data(contentsOf: UsageStore.cacheURL)) == cacheBytes, "Turning sample data off must leave the cache alone")

        // A launch with the switch already on opens straight onto the sample.
        preferences.showSampleData = true
        defer { preferences.showSampleData = false }
        let relaunched = UsageStore(readsKeychain: false)
        check(relaunched.showsSampleData && relaunched.report?.providers.count == 6,
              "A launch with Show sample data on must open on the sample")
        check(relaunched.accountsReport?.providers.map(\.id) == cached.providers.map(\.id),
              "That launch must still hold the real reading for Settings and for later")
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
