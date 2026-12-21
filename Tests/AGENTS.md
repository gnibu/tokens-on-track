# Tests

- Store tests: `UsageStore(readsKeychain: false)`, never `.shared` (keychain prompt hangs `./test.sh`); see `SampleDataTests.swift`.
- Preferences persist across test runs, even failed ones: set values relative to the current one.
