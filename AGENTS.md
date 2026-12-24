# Repository Guidelines

## Project Structure

TouchLab lets an Android tablet control a Mac.

- `mac/Sources/` contains the Swift host and C gesture bridge. See `mac/Shared/` for shared utilities, `mac/Resources/` for app assets, and `mac/Tests/` for regressions.
- `android/app/src/` contains the Java client in `main/java/dev/leo/touchlab/`, resources in `main/res/`, JVM tests in `test/`, and device checks in `deviceTest/`.
- `network/` contains the Go mesh transport and its tests. `tools/mesh/` and `tools/android/` hold build scripts, probes, and Python tests.

## Build and Run Locally

Use an Apple silicon Mac with macOS 15+, Xcode Command Line Tools, Python 3, and Go. Run in order from the repository root.

1. `bash tools/mesh/test.sh --prepare` downloads Headscale, Android tools, and Go dependencies. Subsequent Go builds disable downloads.
2. `bash mac/build.sh` packages the signed host in `dist/`. If a same-version ZIP exists, use the new path printed under `.build/mac/`.
3. `bash tools/android/build.sh` tests the client, then signs and verifies `dist/TouchLab.apk`.

For LAN testing, click **发起连接** on Mac and **扫码连接** on Pad. Select displays and permissions on Mac, then click **允许本次**. Validate three-finger swipes per screen on multi-display Macs.

## Coding Style and Naming

Use four spaces in Swift, Java, and Python. Use `UpperCamelCase` for types, `lowerCamelCase` for Swift and Java methods, and `snake_case` for Python functions. Format Go with `gofmt`. Keep the Swift and Java implementations of `LiveWire` and `VideoWire` in sync.

## Testing Guidelines

Add regression tests for changed behavior. No coverage percentage is enforced. Register new Swift and Java suites in their respective runner scripts.

- `bash mac/test.sh` runs standalone Swift suites such as `VideoWireOrderTest.swift`.
- `bash tools/android/build.sh --test` runs `*Test.java` with assertions enabled and compares gesture output with `android/fixtures/return.tsv`.
- `bash tools/mesh/test.sh unit` runs Go `*_test.go` tests, `go vet`, and build checks.
- `bash tools/android/live-test.sh --recovery` checks gesture recovery over Java–Swift loopback.
- `bash tools/android/product-test.sh` checks encrypted text and screen-bound gestures. Run `bash tools/mesh/pairing-check.sh` for local pairing.
- `python3 -B -m unittest discover -s tools/mesh -p 'test_*.py'` tests mesh tooling. Without full setup, run `python3 -B tools/mesh/headscale.py --prepare` first. Use `-s tools/android` to test Android tooling.

## Commits and Pull Requests

Use imperative subjects like `Fix duplicate swipe recovery`. Push a baseline before fixes. Commit each tested change and run `bash tools/git/push-verified.sh` to push and verify it on `origin`.

PRs should describe behavior, link issues, list checks, and show redacted UI changes. Keep pairing codes, keys, logs, and relay configuration local.
