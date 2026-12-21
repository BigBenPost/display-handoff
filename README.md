<div align="center">

# display-handoff

Automatically turn off your MacBook's built-in display while an active physical external monitor is connected, and turn it back on when unplugged.

![Version](https://img.shields.io/badge/Version-0.1.0-3D5A47?style=flat-square)
![Platform](https://img.shields.io/badge/Platform-macOS%2011%2B-3D5A47?style=flat-square)
![Language](https://img.shields.io/badge/Language-Swift-F05138?style=flat-square)
![Dependencies](https://img.shields.io/badge/Dependencies-None-1E2922?style=flat-square)
![License](https://img.shields.io/badge/License-GPL--3.0-C9995A?style=flat-square)

</div>

A lightweight, zero-dependency, open-source macOS utility that disconnects a MacBook's built-in display while a physical external monitor is active. Keep your MacBook lid open for airflow, keyboard, trackpad, speakers, and Touch ID without keeping the built-in screen lit.

## Display behavior

| Connected displays | Built-in display |
| --- | --- |
| Active, awake, non-mirrored physical external monitor | Off |
| Nothing, asleep/inactive/mirrored external, virtual/AirPlay/Sidecar display, or unreadable metadata | On |

External display detection is **fail-closed**: a non-built-in display counts as a usable physical monitor only when it is online, active, awake (`!CGDisplayIsAsleep`), not a mirror secondary (`CGDisplayMirrorsDisplay == 0`), and `CoreDisplay_DisplayCreateInfoDictionary` returns readable metadata with `kCGDisplayIsAirPlay`, `kCGDisplayIsVirtualDevice`, and Sidecar flags all false. If `CoreDisplay` metadata cannot be read, the display is ignored rather than risking turning off the only visible screen. Virtual-display drivers that report `kCGDisplayIsVirtualDevice` (commonly including DisplayLink setups) are ignored for the same reason; run `display-handoff status` to verify how your monitor or dock is classified.

## Requirements

- macOS 11 or later (build target; see [Compatibility and limitations](#compatibility-and-limitations))
- Xcode Command Line Tools (`xcode-select --install`) for local compilation

## Install and uninstall

Clone the repository into a permanent location (for example `~/.local/share/display-handoff`) — the LaunchAgent points directly at the compiled binary inside that folder.

```bash
git clone https://github.com/BigBenPost/display-handoff.git ~/.local/share/display-handoff
cd ~/.local/share/display-handoff
./install.sh      # builds and smoke-tests the binary, links ~/.local/bin/display-handoff, loads the LaunchAgent
```

`install.sh` smoke-tests the freshly compiled binary before touching an existing installation, refuses to overwrite unrelated files in `~/.local/bin`, and rolls back to the previous binary, plist, symlink, and service if `launchctl bootstrap` fails. To enable verbose logging in the LaunchAgent, run `DISPLAY_HANDOFF_VERBOSE=1 ./install.sh`.

If macOS shows a Login Items notification, allow `display-handoff` under **System Settings → General → Login Items & Extensions**. Make sure `~/.local/bin` is on your `PATH`.

To stop the service, verify that the built-in display is re-enabled, and remove the LaunchAgent, CLI symlink, runtime state (`paused`, `builtin-id`, `watch.lock`), and log files:

```bash
./uninstall.sh
```

If `launchctl bootout` fails while the service is still loaded, `uninstall.sh` aborts without deleting the plist or symlink. The source directory stays untouched and can be deleted afterwards.

## CLI usage

```bash
display-handoff status    # show daemon status, mode (auto/paused), and per-display classification
display-handoff pause     # persist paused mode and re-enable the built-in display
display-handoff resume    # return to auto mode
display-handoff toggle    # switch between auto and paused
display-handoff off       # one-shot manual override; refuses unless an active physical external monitor is connected
display-handoff on        # one-shot manual re-enable (temporary while auto mode is running; use pause to keep it on)
display-handoff watch     # run the daemon loop (single-instance locked; invoked by the LaunchAgent)
display-handoff --version # print the installed version
display-handoff --help    # print command usage
```

## Menu bar & pausing

While running, `display-handoff` adds a menu bar icon that reflects both the current mode and built-in display state (`laptopcomputer.slash` — or `display` on macOS 11–12 — when auto mode has turned the built-in display off, `laptopcomputer` when on in auto mode, and `pause.circle` when paused):

- **Left-click** toggles between auto and paused mode.
- **Right-click** (or **Control-click**) opens a status menu showing the current mode, built-in display state, Pause/Resume toggle, and **Quit display-handoff** (which restores the built-in display and exits cleanly without launchd respawning it).

Pausing creates `~/Library/Application Support/display-handoff/paused`, and resuming removes it. The running daemon checks that file on every evaluation, so mode changes take effect without a restart and persist across logout and reboot.

While paused, the daemon never turns the built-in display off and **continues retrying re-enable if the built-in display is still off** (including when an external monitor is connected or unplugged).

## How it works

- Resolves the private CoreGraphics symbol `CGSConfigureDisplayEnabled` dynamically via `dlsym` and commits changes with `.forSession`, so a reboot resets session display state and missing symbols fail gracefully instead of crashing at launch.
- Runs `watch` under an advisory POSIX lock (`watch.lock`) inside an `NSApplication` with `.accessory` activation policy (no Dock icon) so WindowServer display reconfiguration notifications and `NSWorkspace` wake notifications are serviced.
- Evaluates connected displays on reconfiguration events, system/screen wake, and a 3-second polling timer attached to `.common` run-loop modes (so polling stays active even while the menu is open). Transitions require a 2-second settle window; urgent recovery with no physical external display retries with capped backoff (2 s up to 10 s) and resets immediately on wake or display changes; disable retries back off from 3 s up to 60 s and require 30 s of stable convergence before resetting backoff so macOS revert loops do not thrash.
- Remembers the last seen built-in display ID at `~/Library/Application Support/display-handoff/builtin-id`, validating `CGDisplayIsBuiltin == 1` and invalidating the cache if Quartz reassigns the ID to an external display.
- Writes timestamped logs (`en_US_POSIX`) safely via POSIX `write` (ignoring `ENOSPC`/`EPIPE`) to `~/Library/Logs/display-handoff.log`, rotating at ~2 MiB (keeping `.log.1`). Set `DISPLAY_HANDOFF_VERBOSE=1` to log every evaluation.
- On Macs without a built-in display, `watch` logs once and exits cleanly (`0`) so `KeepAlive: { SuccessfulExit: false }` does not spin.

## Offline transfer to another Mac

`./package.sh [output.zip]` builds a deterministic source-only zip archive via `git archive` (or an explicit allowlist when run outside Git), excluding `.git`, `.github`, untracked files, and symlinks, with a top-level `display-handoff/` directory. Tagged releases publish the same archive with `SHA256SUMS.txt` on [GitHub Releases](https://github.com/BigBenPost/display-handoff/releases). A prebuilt binary is intentionally not distributed because binaries copied between Macs are quarantined by Gatekeeper, whereas compiling locally with `install.sh` avoids quarantine prompts.

1. Copy the zip to the target Mac and unzip it into a parent directory such as `~/.local/share` (the archive already contains a `display-handoff/` root folder):
   ```bash
   mkdir -p ~/.local/share
   unzip display-handoff-v0.1.0.zip -d ~/.local/share
   ```
2. Run `cd ~/.local/share/display-handoff && bash install.sh` (using `bash` avoids quarantine blocks on downloaded scripts).
3. Run `display-handoff status` to verify display classification.

## Recovery

If your external monitor stops displaying an image while the built-in display is off:

1. **Unplug the external monitor cable** — the daemon re-enables the built-in display automatically.
2. **Pause over SSH** — run `display-handoff pause`. This persists paused mode and re-enables the built-in display (and the running daemon keeps retrying if the first attempt fails). Note that bare `display-handoff on` only re-enables temporarily while auto mode is running; the daemon will turn the built-in display off again after a few seconds unless paused or unloaded.
3. **Unload the daemon over SSH**:
   ```bash
   launchctl bootout "gui/$(id -u)/local.display-handoff"
   display-handoff on
   ```
4. **Reboot** — display state is scoped `.forSession` and resets on boot. If the external monitor is still connected at login and auto mode is not paused, unplug the monitor or run `display-handoff pause` so the LaunchAgent does not disable the built-in screen again.

## Compatibility and limitations

- Tested on Apple Silicon macOS with a USB-C external monitor. Compilation is checked in CI for Swift 5, Swift 6, and the `arm64-apple-macos11.0` deployment target, but older macOS versions (11+) and Intel Macs have not been directly hardware-tested.
- Relies on private CoreGraphics / CoreDisplay symbols (`CGSConfigureDisplayEnabled`, `CoreDisplay_DisplayCreateInfoDictionary`), which Apple may change or remove in future macOS releases.
- AirPlay, Sidecar, KVM switch, and DisplayLink hardware behavior has not been individually verified across devices; check `display-handoff status` when connected.
- Fullscreen apps auto-hide the menu bar, so the status icon is visible only on screens where the menu bar is shown.
- The very first launch of a freshly compiled binary can take up to ~1–2 minutes while macOS completes initial verification; subsequent restarts take about a second.

## License

Licensed under the [GNU General Public License v3.0](LICENSE).
