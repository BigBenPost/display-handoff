# display-handoff development

This standalone Swift repository owns the macOS CLI and menu bar utility that turns off a MacBook's built-in display while an active physical external monitor is connected and restores it on disconnect or exit. Start with [README](README.md), [CHANGELOG](CHANGELOG.md), `.github/workflows/ci.yml`, and `.github/workflows/release.yml`.

## Architecture and invariants

- Zero-dependency Swift binary split into pure decision logic (`Decision.swift`) and the macOS CoreGraphics/AppKit CLI & daemon (`main.swift`). Both files must compile cleanly under both `-swift-version 5` and `-swift-version 6`.
- Resolve private symbols (`CGSConfigureDisplayEnabled`, `CoreDisplay_DisplayCreateInfoDictionary`) dynamically via `dlsym`; never link them eagerly.
- External display classification must stay **fail-closed**: a display counts as external only when `CGDisplayIsBuiltin == 0`, CoreDisplay metadata is readable, AirPlay/Sidecar/virtual flags are false, and the display is online, active, awake, and not a mirror secondary.
- Built-in display checks must match `CGDisplayIsBuiltin(id) == 1` strictly (never `!= 0`, since invalid IDs return `-1`), and cached IDs must be invalidated if reassigned to a non-built-in online display.
- `watch` must hold a single-instance POSIX file lock (`watch.lock`) and run inside an `NSApplication` (`.accessory` policy) with its polling timer on `.common` run-loop modes so WindowServer reconfiguration and wake notifications stay serviced even while the menu is open.
- Always commit display configurations with `.forSession` so a reboot resets session display state.
- Never allow `off` or automatic disable when no usable physical external display is present.
- Pausing suppresses automatic disable and actively retries enabling the built-in display if it is still off; the safety net remains active at all times.
- Keep all user-facing CLI text, menu bar labels, comments, filenames, and documentation strictly in English.

## Validation

Run from the repository root on macOS:

```sh
for f in install.sh uninstall.sh package.sh tests/*.sh; do bash -n "$f"; done
shellcheck install.sh uninstall.sh package.sh tests/*.sh
/usr/bin/plutil -lint local.display-handoff.plist
swiftc -swift-version 5 -O Decision.swift main.swift -o /tmp/display-handoff
swiftc -swift-version 6 -O Decision.swift main.swift -o /tmp/display-handoff-swift6
swiftc -swift-version 5 -target arm64-apple-macos11.0 -O Decision.swift main.swift -o /tmp/display-handoff-macos11
swiftc -swift-version 6 -O Decision.swift tests/test_decision.swift -o /tmp/test_decision && /tmp/test_decision
DISPLAY_HANDOFF_BIN=/tmp/display-handoff bash tests/test_install.sh
```

Note that compilation, unit tests, and mocked script/plist checks on CI do not establish real physical display hotplug, sleep/wake, KVM, Sidecar/AirPlay/DisplayLink, or macOS display recovery acceptance on hardware.

## Versioning and releases

Keep `VERSION`, `appVersion` in `main.swift`, the `Version` badge in `README.md`, and the matching `## X.Y.Z` entry in `CHANGELOG.md` synchronized. Releases require an annotated tag (`git tag -a vX.Y.Z -m "Release vX.Y.Z"`) pointing to a commit on `origin/main`. Pushing a `vX.Y.Z` tag triggers `.github/workflows/release.yml`, which enforces strict semver tag format, annotated tag type, `origin/main` ancestry, release immutability, full lint/build/test gates on `macos-15`, deterministic `git archive` packaging with `SHA256SUMS.txt`, and GitHub Release publication using the `CHANGELOG.md` notes.

## Git workflow

Default ongoing development targets the `develop` branch (or short-lived feature/fix branches off `develop`); `main` is reserved for verified releases merged from `develop` and tagged `vX.Y.Z`. Stage named paths, review diffs, and use a single-line Conventional Commits subject (`type[(scope)][!]: description`, no body or trailers). Push only with explicit user authorization.
