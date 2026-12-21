# Changelog

## 0.1.0 — 2026-12-21

- Initial public release of `display-handoff`, a zero-dependency Swift CLI and menu bar daemon targeting macOS 11+.
- Automatically turns off a MacBook's built-in display while an active, awake, non-mirrored physical external monitor is connected and restores it on disconnect, exit, or reboot (`.forSession`), resolving `CGSConfigureDisplayEnabled` dynamically via `dlsym` and validating `CGDisplayIsBuiltin == 1`.
- Uses fail-closed `CoreDisplay` metadata checks (`kCGDisplayIsAirPlay`, `kCGDisplayIsVirtualDevice`, and Sidecar flags) so virtual/AirPlay displays or unreadable metadata never disable the built-in screen.
- Runs inside a single-instance locked `.accessory` `NSApplication` loop with 2 s settle debounce, `.common` run-loop polling, wake/event backoff reset, capped urgent recovery retries (2 s up to 10 s), and revert-resistant disable backoff (3 s up to 60 s with a 30 s stability window).
- Includes menu bar status/toggle/Quit controls with macOS 11+ icon fallbacks, persistent pause/resume mode with active recovery retries, CLI commands (`watch`, `status`, `pause`, `resume`, `toggle`, `on`, `off`, `--version`, `--help`), rollback-safe install/uninstall scripts, deterministic `git archive` source-only zip packaging, unit/integration tests, and gated macOS CI/release workflows.
