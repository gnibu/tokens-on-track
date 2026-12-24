# Changelog

Notable changes, newest first. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and released versions
match the git tags and `CFBundleShortVersionString`. Each release is also
published with generated notes on the
[releases page](https://github.com/gnibu/tokens-on-track/releases).

## [Unreleased]

### Added

- App Store edition: a "Connect your providers" sheet asks for each provider's
  folder in one place, with one Allow button each. It opens the first time
  Settings is opened with no folder allowed, then from Connect providers…,
  which replaces Detect accounts there. A wrong folder is refused with the
  reason, and a folder macOS stopped sharing reads as Needs attention with
  Allow again….
- App Store edition: additional Claude and Codex accounts sit in a sub-menu
  under their provider, and Connect providers… lists them under their row.
  Add another account…, in either place, takes several folders at once and
  names each account after its folder. A Claude folder must hold
  `.claude.json`; any folder was accepted before.
- App Store edition: OpenCode Go can read its login from
  `~/.local/share/opencode` once that folder is allowed, besides a saved key.

- Show sample data, in Settings → Accounts and in the dropdown while no
  service is connected: the menu bar, dropdown and desktop card show example
  readings for every supported service, labelled as sample data. Polling
  pauses, notifications stay quiet and the real `usage.json` is never touched;
  turning it off brings the real reading straight back. It is the demo mode
  App Review uses, since the app has no account of its own.

- Google Antigravity quota: the direct-download build reads the 5-hour and
  weekly limits of each model group (Gemini, Claude/GPT) from the running
  Antigravity app or IDE, over its local language server, and from Google with
  Antigravity's saved sign-in while it is closed. Nothing to set up; the
  provider appears once Antigravity is signed in.

- Google Antigravity in the App Store edition: choose `~/.gemini` in
  Settings → Accounts → Antigravity, and the quota is read while Antigravity
  is open, from the address file its language server writes there. No process
  inspection, no certificate override, and no use of Antigravity's sign-in.

- A separate Settings window with sidebar sections and an account list beside
  the selected account's details. Open it from the dropdown gear or with ⌘,.
- Add account accepts Claude/Codex profile folders, Claude setup tokens, and
  supported provider keys; Detect accounts lists local CLI profiles to add.
  The App Store edition uses explicit folder selection instead of scanning.

- Claude setup tokens: enter one from `claude setup-token` per account under
  **Settings → Accounts**. It replaces the Claude Code login for that account; each
  refresh sends Haiku a short message and reads the 5-hour and weekly limits
  from the reply.
- Hovering a provider's warning in the dropdown or on the desktop card
  suggests a fix: a Claude setup token, a Cursor session token or team Admin
  key, an OpenRouter or OpenCode Go API key in **Settings → Accounts** (or
  replacing a saved one), or running Codex again to refresh its sign-in.
- Claude saved usage resets beside the plan badge, including the restored
  limits, expiry, and confirmation before redemption. Expired and paused
  grants are excluded; availability is checked again before spending one.
  The coin shows the soonest expiry (`exp: 22/10/26`), or the time
  (`exp: 14:22`) once it is less than a day away.
- Codex usage-reset credits: a small ↺ coin with the count sits beside the
  plan badge. Clicking it explains when a reset helps and, once Codex says a
  reset would clear something, spends one after a confirmation.
- Reset alerts (Settings → Alerts, on by default): a notification when a
  weekly or longer quota clears — on schedule or early — and when a provider
  grants a new reset credit. The 5-hour session is never announced.
- A local MCP server (`--mcp`) with a `get_usage` tool, so a coding agent can
  check remaining quota before each task. Settings → Agents copies a setup
  prompt for Claude Code, Codex or any other MCP client.
- OpenCode Go as a usage provider, with 5-hour, weekly, and monthly quota
  windows from its usage API. The direct build discovers active OpenCode
  credentials and supported environment sources; Settings can store a key in
  Keychain for either edition.
- Multiple Claude Code profiles at once — for example Claude Personal beside
  Claude Team — each with its own quota rows, labels, visibility, and plan badge.
  The direct-download build can also notice running Claude Code processes;
  live Team verification still needs a volunteer tester.
- Multiple Codex profiles at once — for example a personal account beside a
  work account — using separate `CODEX_HOME` folders. Each account has its own
  quota rows, label, visibility, stale state, and plan badge.
- Claude and Codex model-specific quota rows, such as `week (Fable)` and
  `week (Spark)`, discovered from provider responses. Each discovered model is
  shown by default, remembered across responses that omit it, and can be hidden
  across every surface from Settings.
- A refresh button on the desktop card, and a spinner on both refresh buttons
  while a poll is in flight.
- Cursor as a usage provider. The signed-in Cursor app session is discovered
  automatically; Settings can also store a team Admin API key or a dashboard
  session token. Personal accounts show the current billing cycle, with Auto,
  API and on-demand rows when those counters are in use.

### Changed

- Development builds display the preceding release, commit distance, short Git
  SHA and dirty state; published app, bundle, DMG and tag versions are stamped
  from one implementation.
- The default refresh interval is 10 minutes (was 15), and 10 is now a
  selectable interval alongside 5, 15, 30 and 60.
- A poll that lands nothing now says the app keeps retrying by itself, instead
  of leaving "No reading yet" looking like a dead end. A provider with no
  reading is named once by the outage line rather than given an empty block of
  its own.
- Polling is now per provider: one that cannot be reached is retried every
  minute on its own, while the providers that answer keep the configured
  interval instead of being asked alongside it. A rejected token or key keeps
  the normal interval.
- OpenRouter connection guidance now points to the manual Keychain-backed API
  key field instead of promising that another Conductor task will reconnect it.

### Fixed

- A Claude account no longer reads "not logged in" while Claude Code is signed
  in, when another Keychain item shares its login's name. The app now reads the
  macOS user's own item, and any other one only when that is missing.
- The dropdown no longer opens in the middle of the screen after a display
  change; it opens under the menu bar item.
- A Cursor reading no longer turns into "please define a budget" at launch
  when its budget came from Cursor itself: a team Admin key using the team's
  spend limit, or a personal dashboard reading. Clearing the local Cursor
  budget now falls back to the team's spend limit straight away.
- Local helper commands with more than 64 KB of output, such as the process
  listing used to find a running Conductor's keys, no longer stall until their
  timeout and come back empty.
- Settings distinguish carried stale readings from connected accounts, preserve
  default profile identities when choosing folders in the App Store edition,
  and reject reconnecting an account to another profile's folder.
- Token-only Claude accounts keep a readable name and their only credential;
  key entry returns immediately after saving and schedules one refresh.

- Usage bars line up with their figures and keep their intended height. A live
  0% now shows in full ink and pace colour; only a carried reading is grey.
- Cursor no longer raises a Keychain prompt for the Cursor app's token or
  Conductor's saved `CURSOR_API_KEY` when a silent source (the Cursor app
  session, environment, a running Conductor process) already works. Once
  macOS hands one over, even with a one-time Allow, it is kept until the app
  quits or Cursor calls it stale.
- Denying a Keychain prompt for another app's item (Claude Code, Cursor,
  Conductor) is remembered: the app stops asking, even after a relaunch, until
  Settings → Keychain → Ask again.
- The usage alert no longer fires while a window is on or under target, e.g.
  61% of the week the day before it resets.
- Alerts no longer repeat every poll when Claude's reset time flips between
  `11:59:59` and `12:00:00`; a reset moving by under an hour is the same window.
- Row labels such as `5h` and `week` no longer render shrunk in the first
  provider block when more than one provider is shown.

## [1.1.0] - 2026-09-16

### Added

- OpenRouter as a budget-backed provider. Enter one monthly USD budget and its
  spend is shown as `day` and `month` windows alongside the Claude and Codex
  quotas. Credentials come from the app's own Keychain item, OpenCode's auth
  file, `OPENROUTER_API_KEY`, or a running Conductor OpenCode process.

## [1.0.1] - 2026-09-10

### Added

- An unversioned `TokensOnTrack.dmg` so the README can link to the latest build
  directly.

### Changed

- Automate Developer ID signing and notarization behind `release.py`.

### Fixed

- Say "out" when a window is fully spent, and say it once.

## [1.0.0] - 2026-09-01

Initial release: a native menu bar app replacing the Übersicht widget, with
Claude and Codex quota, a glass dropdown and desktop card, pace and
working-hours targets, alerts, and a signed, notarized `.dmg`.
