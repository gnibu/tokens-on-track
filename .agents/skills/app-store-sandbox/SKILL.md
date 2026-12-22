---
name: app-store-sandbox
description: Rules and proof loop that keep the sandboxed Mac App Store edition (APP_STORE flag, TokensOnTrack.xcodeproj, configuration AppStore) shippable. Use before any change that adds or changes a provider, reads a file outside the app's container, runs a process (Process, runProcess, /bin/ps, lsof, sqlite3, security), talks to localhost or 127.0.0.1, reads or writes the Keychain, overrides TLS trust, or touches Fetcher.swift, AccountSetup.swift, Antigravity.swift, ProviderFolderAccess.swift, Config/AppStore.entitlements, Config/*.xcconfig or scripts/generate-xcode-project.py; also when someone asks "will this work in the App Store build", "is this sandbox-safe", "will App Review reject this", or a Store build or `./test.sh --store` fails.
---

# Keeping the App Store edition shippable

One set of sources builds two apps. The direct download (`./build.sh`,
`release.py`, SwiftPM) is not sandboxed. The Store edition (Xcode scheme
**Tokens on Track**, configuration `AppStore`, `-D APP_STORE`) runs in App
Sandbox with only the four entitlements in `Config/AppStore.entitlements`:
`app-sandbox`, `network.client`, `files.user-selected.read-only`,
`files.bookmarks.app-scope`. Adding an entitlement is a review event, not a fix.

## The rule

**Anything that only works unsandboxed goes inside `#if !APP_STORE`, and the
Store edition gets a sandbox-safe way in, or no way in at all.** Put the
direct-only *code* behind the flag, not just the call: dead code with another
company's client ID or a binary path still ships in the Store binary unless the
optimizer happens to drop it.

The Store edition's sanctioned ways in, all already in the code:

| Way in | Used by | Code |
| --- | --- | --- |
| Folder the user picks in `NSOpenPanel`, kept as a read-only security-scoped bookmark | Codex (`~/.codex`), Cursor (`…/Cursor/User/globalStorage`), Antigravity (`~/.gemini`), OpenCode Go (`~/.local/share/opencode`), additional Claude and Codex profiles | `ProviderFolderAccess`, `ProviderFolderRow`, `ConnectProvidersSheet`, `CodexAccountAccess`, `ClaudeAccountAccess` |
| Key or token the user pastes in Settings, stored in the app's own Keychain item | OpenCode Go, OpenRouter, Cursor admin key, Claude setup token | `*Keychain.swift`, `AccountSetup.swift` |
| Another app's Keychain item via `/usr/bin/security`, behind macOS's own consent prompt, read only | Claude Code login | `Fetcher.keychainSecret` |
| A local server whose address and token come from a file in a granted folder | Antigravity (`daemon/hub_<port>.json`, plain HTTP on 127.0.0.1) | `fetchAntigravityGranted` in `Antigravity.swift` |

## What the sandbox actually stops

Measured on 2026-12-09 with a harness compiled from `Sources/AIUsage` with
`-D APP_STORE`, wrapped in an app bundle and ad-hoc signed with exactly
`Config/AppStore.entitlements`:

- `/bin/ps -axww` cannot run at all; `/usr/sbin/lsof` exits 1 with no output.
  Process discovery (Claude/Codex profiles from running CLIs, Conductor keys,
  Antigravity's language server) is impossible, not just discouraged.
- Files outside the container are unreadable (`~/.gemini/antigravity/daemon`
  gave Cocoa error 257) until the user picks the folder. `~` and
  `NSHomeDirectory()` point into the container: use
  `ProfileFolderIdentity.userHome` for the real home.
- Child processes run and inherit the sandbox: `/usr/bin/sqlite3` on a granted
  `state.vscdb` and `/usr/bin/security` work. A helper can never reach more than
  the app itself can.
- Plain `http://127.0.0.1:<port>` works with `network.client` and no ATS key in
  Info.plist (HTTP 200 from Antigravity's language server).
- **Not stopped:** reading another app's bundle. The harness mapped all 204 MB
  of `/Applications/Antigravity.app/Contents/Resources/bin/language_server`.
  Pulling a secret out of it is blocked by App Review, below, not by the
  sandbox, so "it ran in the Store build" proves nothing about it.

## What App Review rejects even when the sandbox allows it

- Extracting another company's secret (Antigravity's OAuth client secret,
  fingerprint-matched in its binary by `AntigravitySignIn.clientSecret`) or
  signing in as another app's OAuth client.
  [5.2](https://developer.apple.com/app-store/review/guidelines/#intellectual-property)
  (5.2.2: permission to use third-party services), and misleading behaviour
  under [2.5.1](https://developer.apple.com/app-store/review/guidelines/#software-requirements)
  / [2.5.2](https://developer.apple.com/app-store/review/guidelines/#software-requirements)
  (self-contained, public APIs only, no code that changes what the app does).
- Writing another app's credentials. The Store build never refreshes or
  rewrites Claude, Codex, Cursor, OpenCode or Antigravity logins.
- Overriding certificate trust. Not a sandbox rule but this project's: the
  Store build has no `URLSessionDelegate` trust override (`LoopbackTrust` is
  direct-only). Antigravity's plain-HTTP port made it unnecessary.

Claude, Codex, Cursor's personal usage and Antigravity already use undocumented
first-party endpoints (README, "How it works"; `docs/app-store-release.md`,
5.2); OpenRouter and Cursor's Admin key use documented ones. Prefer a documented
API when one exists. Otherwise a new provider must not make that worse: the
user's own data, read through a way in from the table, is the line.

## Before the PR: the proof loop

```sh
.agents/skills/app-store-sandbox/proof.sh
```

It runs `./test.sh --store`, archives the Store edition exactly as
`docs/app-store-build.md` does (log in `.build/store-archive.log`), compares the
signed `com.apple.security.*` entitlements with `Config/AppStore.entitlements`,
and fails if direct-only markers (Google OAuth client, `daily-cloudcode-pa`,
`/Applications/Antigravity.app`, the CSRF environment name) are in the Store
binary. Short literals such as `"/bin/ps"` are stored inline by Swift and cannot
be grepped, so that check covers long strings only. Run `./test.sh` too: the
direct edition must keep its behaviour.

After adding or removing a Swift file, run `python3 scripts/generate-xcode-project.py`
first: `test.sh` compiles every file in `Sources/AIUsage`, but the Xcode project
lists its sources, so a missing one passes the tests and breaks or drops out of
the archive. Nothing runs on macOS in GitHub Actions: hosted Mac runners are
headless (a Settings window test fails there) and often get no runner at all
(tried on PR #47, 2026-12-09). The local proof loop is the only gate.

Tests that use direct-only symbols go behind `#if !APP_STORE` in
`Tests/RegressionTests.swift` (see `testAntigravityServerIsFound`), or
`./test.sh --store` stops compiling.

## When a provider cannot be sandbox-safe

Say so in the PR, keep it out of the Store build entirely (Settings list in
`SettingsWindow.swift`, fetch path in `Fetcher.fetch`), and keep it out of the
Store listing: **the App Store description must never name a provider the Store
build cannot read.** When one lands in the Store build, tell the person so they
can add it to the listing and upload a new build.

## Scar

PR #46 added Antigravity with `ps`/`lsof` discovery, a self-signed trust
handler and a client secret read from Antigravity's binary. It was gated
correctly, so the Store build shipped without Antigravity, but nothing
recorded why or how to bring it back. The way back turned out to be a file the
language server writes while it runs, `~/.gemini/antigravity*/daemon/hub_<port>.json`
(`httpPort`, `httpsPort`, `csrfToken`), found by listing that folder rather than
by inspecting processes. Look on disk for what a process advertises before
deciding a provider is direct-only.
