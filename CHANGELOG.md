# Changelog

## 0.1.0 — 2026-12-21

Initial public release of `display-handoff`, a zero-dependency Swift CLI and menu bar daemon targeting macOS 11+.

### Automatic display handoff & safety

- Turns off a MacBook's built-in display while an active, awake, non-mirrored physical external monitor is connected, and restores it on disconnect, exit, or reboot (`.forSession`).
- Resolves `CGSConfigureDisplayEnabled` dynamically via `dlsym` and validates `CGDisplayIsBuiltin == 1`.
- Uses fail-closed `CoreDisplay` metadata checks (`kCGDisplayIsAirPlay`, `kCGDisplayIsVirtualDevice`, and Sidecar flags) so virtual/AirPlay displays or unreadable metadata never disable the built-in screen.

### Daemon loop & retry pacing

- Runs inside a single-instance locked `.accessory` `NSApplication` loop with `.common` run-loop polling and a 2 s settle debounce.
- Resets backoff on wake and display events, retries urgent recovery with capped backoff (2 s up to 10 s), and applies revert-resistant disable backoff (3 s up to 60 s with a 30 s stability window).

### Menu bar & CLI controls

- Adds menu bar status, toggle, and Quit controls with macOS 11+ icon fallbacks.
- Supports persistent pause/resume mode with active recovery retries whenever the built-in display remains off.
- Provides CLI commands and flags: `watch`, `status`, `pause`, `resume`, `toggle`, `on`, `off`, `--version`, and `--help`.

### Installation, packaging & CI

- Includes rollback-safe install/uninstall scripts and deterministic `git archive` source-only zip packaging.
- Ships with unit/integration tests and gated macOS CI/release workflows.
