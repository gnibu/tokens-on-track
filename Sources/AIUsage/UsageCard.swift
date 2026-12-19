import SwiftUI

/// The reading itself. Two densities of the same content: the roomy one the
/// desktop card uses, and the tighter one that fits the dropdown's Usage tab.
/// Both are driven by the same rows so the two can never drift apart.

/// Column widths and type sizes — the only difference between the two.
struct RowMetrics {
    let label: CGFloat
    let percent: CGFloat
    let reset: CGFloat
    let trackHeight: CGFloat
    let gap: CGFloat
    let labelSize: CGFloat
    let percentSize: CGFloat
    let resetSize: CGFloat
    /// The provider mark beside the name, sized to the cap height of the name
    /// rather than to its point size, so it reads as a sibling of the word.
    let markSize: CGFloat
    let glows: Bool

    static let card = RowMetrics(
        label: 112, percent: 46, reset: 88, trackHeight: 14, gap: 12,
        labelSize: 14, percentSize: 14, resetSize: 12, markSize: 16, glows: true
    )

    // Leave room for a scoped model label such as "week (Fable)".
    static let menu = RowMetrics(
        label: 112, percent: 38, reset: 70, trackHeight: 12, gap: 10,
        labelSize: 12, percentSize: 12, resetSize: 11, markSize: 14, glows: false
    )
}

private func providerShowsCost(_ provider: Provider, preferences: Preferences) -> Bool {
    switch provider.kind {
    case "cursor": return preferences.showCursorCosts
    case "openrouter": return preferences.showOpenRouterCosts
    default: return false
    }
}

// --------------------------------------------------------------------- //

/// 1a — the free-standing glass card: summary line, hairline, then a block per
/// provider with the word for how that provider on its own is doing.
struct DesktopUsageCard: View {
    @EnvironmentObject private var store: UsageStore
    @ObservedObject private var preferences = Preferences.shared
    var timing: Pace.Timing?

    var body: some View {
        let timing = timing ?? Pace.Timing(schedule: preferences.workSchedule)
        let display = store.report?.displaying(
            hiding: preferences.hiddenProviders,
            hidingModels: preferences.hiddenModelLimits
        )
        let verdict = Pace.verdict(display, mode: preferences.percentMode, timing: timing)
        let shown = display?.providers ?? []
        // A provider with nothing to draw is named once by `OutageNotice`
        // above; an empty block under it only repeats that. So the blocks are
        // the providers with a reading, and a carried one still counts.
        let blocks = shown.filter(\.hasVisibleReading)
        let noReading = display?.hasNoReading ?? false
        let retrying = noReading || (display?.needsFastRetry ?? false)

        VStack(alignment: .leading, spacing: 18) {
            header(verdict, noReading: noReading)

            if store.showsSampleData { SampleDataNotice(size: 12) }

            OutageNotice(providers: shown, size: 12)

            if retrying {
                RetryNotice(size: 12)
            }

            Glass.hairline

            if !blocks.isEmpty {
                ForEach(blocks) { provider in
                    ProviderBlock(
                        provider: provider,
                        metrics: .card,
                        mode: preferences.percentMode,
                        timing: timing,
                        showsCost: providerShowsCost(provider, preferences: preferences),
                        worstRow: verdict.rowKey
                    )
                }
            } else if shown.isEmpty {
                Text(store.isRefreshing ? "fetching…" : "no data yet")
                    .font(.system(size: 13))
                    .foregroundStyle(Glass.ink(0.5))
            }
        }
    }

    private func header(_ verdict: Pace.Verdict, noReading: Bool) -> some View {
        HStack(spacing: 12) {
            UsageRing(
                percent: verdict.percent,
                color: verdict.color,
                target: verdict.target,
                size: 40
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(verdict.source.map { "WORST — \($0.uppercased())" } ?? "TOKENS ON TRACK")
                    .font(.system(size: 11, weight: .regular))
                    .kerning(1.4)
                    .foregroundStyle(Glass.ink(0.5))
                Text(verdict.line)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(verdict.hot ? Color(red: 1, green: 0.788, blue: 0.788) : .white)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 3) {
                Text(store.report?.updatedLabel ?? "--:--")
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(Glass.ink(0.7))
                Text(statusText(noReading: noReading))
                    .font(.system(size: 11))
                    .foregroundStyle(Glass.ink(0.4))
            }
            .fixedSize()

            GlassButton(
                label: "",
                systemImage: "arrow.clockwise",
                enabled: !store.isRefreshing,
                spinning: store.isRefreshing
            ) {
                Task { await store.refresh() }
            }
            .help("Refresh now")
        }
    }

    /// The second line of the clock column. "just now" is when the poll ran, not
    /// when a reading landed, so a failed poll says so instead of claiming a
    /// freshness the card cannot back up.
    private func statusText(noReading: Bool) -> String {
        if store.isRefreshing { return "refreshing…" }
        if noReading { return "retrying…" }
        return store.report?.ageLabel() ?? "never"
    }
}

// --------------------------------------------------------------------- //

/// 1b — the Usage tab: one summary pill, then the same rows a size down.
struct MenuUsageView: View {
    @EnvironmentObject private var store: UsageStore
    @ObservedObject private var preferences = Preferences.shared

    var body: some View {
        let timing = Pace.Timing(schedule: preferences.workSchedule)
        let display = store.report?.displaying(
            hiding: preferences.hiddenProviders,
            hidingModels: preferences.hiddenModelLimits
        )
        let verdict = Pace.verdict(display, mode: preferences.percentMode, timing: timing)
        let shown = display?.providers ?? []
        let blocks = shown.filter(\.hasVisibleReading)

        VStack(alignment: .leading, spacing: 16) {
            if store.showsSampleData { SampleDataNotice(size: 11) }

            summary(verdict)

            OutageNotice(providers: shown, size: 11)

            if !blocks.isEmpty {
                VStack(alignment: .leading, spacing: 11) {
                    ForEach(blocks) { provider in
                        ProviderBlock(
                            provider: provider,
                            metrics: .menu,
                            mode: preferences.percentMode,
                            timing: timing,
                            showsNote: false,
                            showsCost: providerShowsCost(provider, preferences: preferences),
                            worstRow: verdict.rowKey
                        )
                    }
                }
            } else if shown.isEmpty {
                if !store.isRefreshing, store.report?.visibleProviders.isEmpty ?? true {
                    noServiceYet
                } else {
                    Text(store.isRefreshing ? "fetching…" : "no data yet")
                        .font(.system(size: 12))
                        .foregroundStyle(Glass.ink(0.5))
                }
            }
        }
    }

    /// Nothing is set up on this Mac, so no poll will ever fill the list.
    /// Say what to do, and offer the sample so the app can still be seen.
    private var noServiceYet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("No service connected yet. Connect one in Settings › Accounts, or see the app with sample data.")
                .font(.system(size: 12))
                .foregroundStyle(Glass.ink(0.6))
                .fixedSize(horizontal: false, vertical: true)
            GlassButton(label: "Show sample data", systemImage: "eye") {
                preferences.showSampleData = true
            }
        }
    }

    private func summary(_ verdict: Pace.Verdict) -> some View {
        HStack(spacing: 12) {
            UsageRing(
                percent: verdict.percent,
                color: verdict.color,
                target: verdict.target,
                size: 36
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(verdict.headline)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                Text(verdict.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Glass.ink(0.5))
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(
            RoundedRectangle(cornerRadius: Glass.groupRadius, style: .continuous)
                .fill(Color.white.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Glass.groupRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
    }
}

// --------------------------------------------------------------------- //

/// Why a provider has no reading, said once for the whole card and in amber
/// rather than red: a missed poll is a gap in what we know, not a warning about
/// spending, and the rows below still say everything we do know.
struct OutageNotice: View {
    @ObservedObject private var dismissals = OutageDismissals.shared
    // Shown inline on hover, not as a .help tooltip: both panels are
    // nonactivating, and AppKit only draws tooltips for the active app.
    @State private var hovered: Provider.ID?

    /// Already filtered to what the surface draws — a hidden or never-set-up
    /// provider is not reported as an outage.
    let providers: [Provider]
    let size: CGFloat
    private let savedKey: (Provider) -> Bool

    /// `hovered` lets a test draw the hint open; `savedKey` keeps it out of
    /// the real Keychain.
    init(
        providers: [Provider],
        size: CGFloat,
        hovered: Provider.ID? = nil,
        savedKey: @escaping (Provider) -> Bool = OutageNotice.hasSavedKey
    ) {
        self.providers = providers
        self.size = size
        self.savedKey = savedKey
        _hovered = State(initialValue: hovered)
    }

    var body: some View {
        let down = providers.filter {
            OutageDismissals.reason(for: $0) != nil && !dismissals.isDismissed($0)
        }

        if !down.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(down) { provider in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "exclamationmark.circle")
                                .font(.system(size: size))
                            Text(Self.line(provider))
                                .font(.system(size: size))
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 0)

                            Button {
                                dismissals.dismiss(provider)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: size - 1, weight: .medium))
                                    .foregroundStyle(Glass.ink(0.5))
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                            .accessibilityLabel("Dismiss warning for \(provider.name)")
                            .help("Dismiss this warning until the problem changes or happens again after recovery")
                        }
                        if hovered == provider.id, let hint = Self.hint(provider, savedKey: savedKey) {
                            Text(hint)
                                .font(.system(size: size - 1))
                                .foregroundStyle(Glass.ink(0.7))
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.leading, size + 6)
                        }
                    }
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { hovered = provider.id } else if hovered == provider.id { hovered = nil }
                    }
                }
            }
            .foregroundStyle(Pace.warn.opacity(0.92))
        }
    }

    /// A stale provider still has rows below, so the notice has to say which
    /// reading those rows are — otherwise the numbers look current.
    static func line(_ provider: Provider) -> String {
        let reason = OutageDismissals.reason(for: provider) ?? "no reading"
        // Only name the reading's age when its rows are actually on screen; a
        // stale-and-empty provider shows "no recent reading" instead of rows, so
        // "· rows from …" would point at nothing.
        guard provider.stale, provider.hasVisibleReading, let measured = provider.measuredAt else {
            return "\(provider.name): \(reason)"
        }
        return "\(provider.name): \(reason) · rows from \(Pace.clockLabel(measured))"
    }

    /// The way out of a warning that keeps coming back: a credential of the app's
    /// own (a Claude setup token, or a provider key) does not go stale with
    /// another app's sign-in; Codex has none, so its CLI has to refresh it.
    static func hint(
        _ provider: Provider,
        savedKey: (Provider) -> Bool = OutageNotice.hasSavedKey
    ) -> String? {
        // A missing budget is not a credential problem; its warning already says the fix.
        if provider.needsBudget { return nil }
        let saved = savedKey(provider)
        switch provider.kind {
        case "claude":
            return !saved
                ? "If this keeps happening, add a setup token to this account in Settings → Accounts (run claude setup-token to create one). It reads usage another way, so this warning should stop."
                : "If this keeps happening, the setup token saved for this account may have been revoked: replace it in Settings → Accounts (run claude setup-token to create a new one)."
        case "codex":
            return "If this keeps happening, run Codex once for this account so it refreshes its sign-in, or run codex login if it says you are signed out."
        case "cursor":
            // A personal Cursor API key cannot read usage (see AccountSetup.credentialHelp).
            return !saved
                ? "If this keeps happening, add a Cursor session token or team Admin API key in Settings → Accounts; a personal API key cannot read usage. On a personal account, opening Cursor once refreshes its sign-in."
                : "If this keeps happening, the key saved in Settings → Accounts may have been revoked, or be a personal key that cannot read usage: replace it with a session token or team Admin API key."
        case "openrouter": return keyHint("OpenRouter", saved: saved)
        case "opencode-go": return keyHint("OpenCode Go", saved: saved)
        case "antigravity":
            #if APP_STORE
            return "If this keeps happening, open Antigravity and check you are signed in, and that ~/.gemini is chosen in Settings → Accounts. The quota is read from Antigravity while it runs."
            #else
            return "If this keeps happening, open Antigravity and check you are signed in. The quota is read from Antigravity while it runs, or from its saved Google sign-in when it is closed."
            #endif
        default: return nil
        }
    }

    /// Whether the app holds its own credential for this provider: a Claude
    /// setup token, or a key saved in Settings.
    static func hasSavedKey(_ provider: Provider) -> Bool {
        switch provider.kind {
        case "claude": return ClaudeSetupTokenKeychain.read(account: provider.id) != nil
        case "cursor": return CursorKeychain.read() != nil
        case "openrouter": return OpenRouterKeychain.read() != nil
        case "opencode-go": return OpenCodeGoKeychain.read() != nil
        default: return false
        }
    }

    private static func keyHint(_ name: String, saved: Bool) -> String {
        saved
            ? "If this keeps happening, the \(name) key saved in Settings → Accounts may have been revoked: replace it there."
            : "If this keeps happening, add a \(name) API key in Settings → Accounts. The app reads it directly, so it does not go stale when another app's sign-in does."
    }
}

// --------------------------------------------------------------------- //

/// Says, above the rows, that they are the built-in sample and not the
/// reader's usage, with the way back to the real reading one click away.
struct SampleDataNotice: View {
    let size: CGFloat

    static let tint = Color(red: 0.553, green: 0.761, blue: 1.000)   // #8dc2ff

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "eye")
                .font(.system(size: size, weight: .medium))
            Text(UsageStore.sampleDataLabel)
                .font(.system(size: size, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            GlassLink(title: "Turn off") { Preferences.shared.showSampleData = false }
                .accessibilityLabel("Turn off sample data")
        }
        .foregroundStyle(Self.tint)
        .padding(.vertical, 7)
        .padding(.horizontal, 11)
        .background(
            RoundedRectangle(cornerRadius: Glass.groupRadius, style: .continuous)
                .fill(Self.tint.opacity(0.13))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Glass.groupRadius, style: .continuous)
                .strokeBorder(Self.tint.opacity(0.32), lineWidth: 1)
        )
    }
}

// --------------------------------------------------------------------- //

/// A poll has run and nothing landed. Rather than let the empty card read as a
/// dead end, one line says the app keeps asking by itself — the refresh button
/// beside it is for retrying now rather than waiting out the interval.
struct RetryNotice: View {
    @EnvironmentObject private var store: UsageStore
    let size: CGFloat

    var body: some View {
        HStack(spacing: 7) {
            GlassSpinner(size: size + 1)
            Text("Retrying automatically \(store.retryCadenceLabel)")
                .font(.system(size: size))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Glass.ink(0.55))
    }
}

// --------------------------------------------------------------------- //

struct ProviderBlock: View {
    let provider: Provider
    let metrics: RowMetrics
    /// Which reading the percentage column quotes. Passed down rather than read
    /// from `Preferences` here, so one observer at the top of each surface
    /// redraws the whole list.
    var mode: Pace.PercentMode = .budget
    var timing = Pace.Timing()
    var showsNote: Bool = true
    var showsCost: Bool = false
    /// The row the summary above is speaking for, marked here so the reader can
    /// trace the ring back to the window it came from.
    var worstRow: String? = nil

    @State private var showsCredits = false

    /// Rows sit under the provider name, not under the mark — icon + gap from the header.
    private var rowLeadingInset: CGFloat {
        BrandGlyph.width(for: provider.kind, height: metrics.markSize) + 9
    }

    var body: some View {
        let note = Pace.note(provider, timing: timing)

        let expiries = (provider.resetCredits?.claudeGrants ?? []).compactMap { grant in
            grant.endsAt.map { Date(timeIntervalSince1970: Double($0)) }
        }
        let now = Date()
        // Also tick a day before each expiry, when the badge switches from date to time.
        let ticks = expiries.flatMap { [$0.addingTimeInterval(-24 * 3600), $0] }.filter { $0 > now }.sorted()
        TimelineView(.explicit([now] + ticks)) { context in
            let resetCredits = provider.resetCredits?.current(at: context.date)
            VStack(alignment: .leading, spacing: metrics.labelSize == 14 ? 10 : 9) {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    BrandMark(provider: provider.kind, size: metrics.markSize)
                        // Marks are centred on their own box, names sit on a
                        // baseline; aligning the two by eye keeps the row level.
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - metrics.markSize * 0.14 }

                    Text(provider.name)
                        .font(.system(size: metrics.labelSize + 3, weight: .semibold))
                        .foregroundStyle(.white)

                    if let plan = provider.plan, !plan.isEmpty {
                        planBadge(plan)
                    }

                    if provider.stale {
                        Text("stale")
                            .font(.system(size: metrics.resetSize))
                            .foregroundStyle(Glass.ink(0.5))
                            .help(provider.measuredAt.map {
                                "Last reading from \(Pace.clockLabel($0))"
                            } ?? "Showing the last successful reading")
                    }

                    if let credits = resetCredits, credits.available > 0 {
                        ResetCreditBadge(credits: credits, expiry: credits.expiryLabel(at: context.date), size: metrics.labelSize) {
                            showsCredits.toggle()
                        }
                    }

                    Spacer(minLength: 6)

                    if showsNote, let note {
                        Text(note.text)
                            .font(.system(size: 12))
                            .foregroundStyle(note.color)
                    }
                }

                // Stays open after the last credit is spent, so the outcome is read.
                if showsCredits, let credits = resetCredits {
                    ResetCreditStrip(provider: provider, credits: credits, size: metrics.labelSize) {
                        showsCredits = false
                    }
                    .padding(.leading, rowLeadingInset)
                }

                // Only providers with a reading reach here: one with nothing to
                // draw is named once by `OutageNotice` instead of getting an empty
                // block of its own. Carried rows are dimmed, so they cannot be
                // mistaken for numbers just measured.
                VStack(alignment: .leading, spacing: metrics.labelSize == 14 ? 10 : 9) {
                    ForEach(provider.windows) { window in
                        UsageRow(
                            window: window,
                            metrics: metrics,
                            mode: mode,
                            timing: timing,
                            showsCost: showsCost,
                            isWorst: worstRow == Report.rowKey(provider: provider, window: window),
                            dimmed: provider.stale
                        )
                    }
                }
                .padding(.leading, rowLeadingInset)
            }
        }
    }

    @ViewBuilder
    private func planBadge(_ plan: String) -> some View {
        let text = Text(plan.uppercased())
            .font(.system(size: metrics.labelSize == 14 ? 11 : 10, weight: .semibold))
            .kerning(1)

        if showsNote {
            text
                .foregroundStyle(Glass.ink(0.72))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.white.opacity(0.14))
                )
        } else {
            text.foregroundStyle(Glass.ink(0.5))
        }
    }
}

/// A provider's free reset credits as a small coin and count beside the plan.
/// Quiet on purpose: they matter on the day a limit is hit, not every glance.
struct ResetCreditBadge: View {
    let credits: ResetCredits
    let expiry: String?
    let size: CGFloat
    let action: () -> Void

    @State private var hovering = false

    static let gold = Color(red: 0.94, green: 0.79, blue: 0.42)

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "arrow.counterclockwise.circle.fill")
                    .font(.system(size: size - 1, weight: .semibold))
                    .foregroundStyle(Self.gold.opacity(hovering ? 1 : 0.8))
                Text("\(credits.available)")
                    .font(.system(size: size - 2, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Glass.ink(hovering ? 0.9 : 0.6))
                if let expiry {
                    Text(expiry)
                        .font(.system(size: size - 3))
                        .monospacedDigit()
                        .foregroundStyle(Glass.ink(hovering ? 0.7 : 0.45))
                        .padding(.leading, 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .help(credits.available == 1 ? "1 usage reset available" : "\(credits.available) usage resets available")
    }
}

/// Opened from the coin: what a reset does, and a confirmed way to spend one.
/// The button only arms when the provider says a reset would clear something;
/// otherwise it explains when the credit is worth using.
struct ResetCreditStrip: View {
    let provider: Provider
    let credits: ResetCredits
    let size: CGFloat
    let close: () -> Void

    @EnvironmentObject private var store: UsageStore
    @State private var stage = Stage.idle
    @State private var confirmedGrant: ClaudeResetGrant?

    private enum Stage: Equatable {
        case idle
        case confirming
        case redeeming
        case done(String)
    }

    var body: some View {
        let count = credits.available == 1 ? "1 reset" : "\(credits.available) resets"
        let usable = credits.usableNow > 0 && !provider.stale
        let confirmedUsable = usable && (confirmedGrant.map { selected in
            credits.claudeGrants?.contains(where: { $0.id == selected.id && $0.usable }) == true
        } ?? (provider.kind != "claude"))

        VStack(alignment: .leading, spacing: 8) {
            switch stage {
            case .idle:
                if provider.kind == "claude" {
                    text(credits.available == 0 ? "No resets available right now." : "\(count) available.")
                    if let grant = credits.nextClaudeGrant {
                        text(grant.scopeDescription)
                        if let expiry = grant.expiryDescription { text(expiry) }
                    }
                    if provider.stale {
                        text("Refresh usage before using a reset.")
                    } else if !usable && credits.available > 0 {
                        text("Claude isn't allowing this reset right now. Check Settings → Usage in Claude.")
                    }
                } else {
                    text(usable
                        ? "\(count) available. Using one clears this account's limits right away."
                        : "\(count) saved. Nothing needs resetting yet — use one when you hit a limit, here or with /usage in Codex.")
                }
                HStack(spacing: 8) {
                    GlassButton(label: "Use a reset…", enabled: usable) {
                        confirmedGrant = credits.nextClaudeGrant
                        stage = .confirming
                    }
                    GlassLink(title: "Close", action: close)
                }
            case .confirming:
                if let grant = confirmedGrant {
                    text(grant.scopeDescription)
                    if let expiry = grant.expiryDescription { text(expiry) }
                }
                if confirmedUsable {
                    text(credits.available == 1
                        ? "Use your only reset on \(provider.name) now? This cannot be undone."
                        : "Use one reset on \(provider.name) now? \(credits.available - 1) will remain. This cannot be undone.")
                } else {
                    text("This reset is no longer usable. Cancel and refresh usage to check availability.")
                }
                HStack(spacing: 8) {
                    GlassButton(label: "Use reset", prominent: true, enabled: confirmedUsable) { redeem() }
                    GlassLink(title: "Cancel") { stage = .idle }
                }
            case .redeeming:
                HStack(spacing: 8) {
                    GlassSpinner(size: 12)
                    text("Resetting…")
                }
            case .done(let message):
                text(message)
                GlassLink(title: "Close", action: close)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(ResetCreditBadge.gold.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(ResetCreditBadge.gold.opacity(0.22), lineWidth: 1)
        )
    }

    private func text(_ string: String) -> some View {
        // The same size as the row labels beneath it.
        Text(string)
            .font(.system(size: size))
            .foregroundStyle(Glass.ink(0.75))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func redeem() {
        stage = .redeeming
        Task {
            let outcome = await store.redeemResetCredit(providerID: provider.id, claudeGrantID: confirmedGrant?.id)
            stage = .done(outcome.message)
        }
    }
}

/// The provider mark beside its name, drawn from the same outline the menu bar
/// uses. Monochrome and uniformly scaled, per the trademark note on
/// `BrandGlyph` — pace colour stays on the track and the ring.
struct BrandMark: View {
    let provider: String
    let size: CGFloat
    var opacity: Double = 0.9

    var body: some View {
        let width = BrandGlyph.width(for: provider, height: size)

        Group {
            if let outline = BrandGlyph.path(
                for: provider,
                fitting: NSSize(width: width, height: size),
                flipped: false
            ) {
                // Even-odd, as the outline was parsed: the marks carry counters
                // a nonzero fill would flood.
                Path(outline.cgPath).fill(style: FillStyle(eoFill: true))
            } else {
                // The monogram the menu bar falls back to, at this size.
                Text(String(provider.prefix(1)).uppercased())
                    .font(.system(size: size * 0.78, weight: .semibold))
            }
        }
        .foregroundStyle(Glass.ink(opacity))
        .frame(width: width, height: size)
    }
}

struct UsageRow: View {
    let window: UsageWindow
    let metrics: RowMetrics
    var mode: Pace.PercentMode = .budget
    var timing = Pace.Timing()
    var showsCost: Bool = false
    var isWorst: Bool = false
    /// A carried reading: same type size as a live one, only quieter ink.
    var dimmed: Bool = false

    private func rowInk(_ level: Double) -> Color {
        Glass.ink(dimmed ? level * 0.55 : level)
    }

    var body: some View {
        let reading = Pace.reading(window, mode: mode, timing: timing)
        let cost = showsCost ? OpenRouterBudget.detail(for: window) : nil

        HStack(alignment: .firstTextBaseline, spacing: metrics.gap) {
            VStack(alignment: .leading, spacing: 1) {
                Text(window.label)
                    .font(.system(size: metrics.labelSize, weight: isWorst ? .semibold : .regular))
                    .foregroundStyle(rowInk(isWorst ? 0.95 : 0.6))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.75)
                    .allowsTightening(true)
                    // Without this, stacking a second provider block under the
                    // first shrank the first block's labels to the 0.75 floor
                    // (rendered and compared). The scale is meant for width only.
                    .fixedSize(horizontal: false, vertical: true)
                if let cost {
                    Text(cost)
                        .font(.system(size: max(8, metrics.labelSize - 4)))
                        .monospacedDigit()
                        .foregroundStyle(rowInk(0.4))
                        .lineLimit(1)
                }
            }
            .frame(width: metrics.label, alignment: .leading)

            UsageTrack(
                percent: window.percent,
                target: Pace.targetPercent(window, timing: timing),
                palette: Pace.palette(window, timing: timing),
                height: metrics.trackHeight,
                glows: metrics.glows,
                dimmed: dimmed
            )
            .alignmentGuide(.firstTextBaseline) { dimensions in
                // Centre the bar on the figures beside it: half their cap height
                // above the baseline.
                dimensions[VerticalAlignment.center] + metrics.percentSize * 0.35
            }

            // Dimmed when the window is too young to have a stable target
            // comparison, so a dash reads as "not yet" rather than as a reading
            // in its own right. A live 0% is a reading, so it stays full ink.
            Text(reading.text)
                .font(.system(size: metrics.percentSize, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(rowInk(reading.hasValue ? 1 : 0.55))
                .frame(width: metrics.percent, alignment: .trailing)

            Text(Pace.resetLabel(window.resetsAt))
                .font(.system(size: metrics.resetSize, weight: .regular, design: .monospaced))
                .foregroundStyle(rowInk(0.45))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: metrics.reset, alignment: .trailing)
        }
    }
}
