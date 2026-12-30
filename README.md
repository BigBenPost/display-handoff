<div align="center">

# display-handoff

Automatically turn off your MacBook's built-in display while an active physical external monitor is connected, and turn it back on when unplugged.

![Version](https://img.shields.io/badge/Version-0.1.0-3D5A47?style=flat-square)
![Platform](https://img.shields.io/badge/Platform-macOS%2011%2B-3D5A47?style=flat-square)
![Language](https://img.shields.io/badge/Language-Swift-F05138?style=flat-square)
![Dependencies](https://img.shields.io/badge/Dependencies-None-1E2922?style=flat-square)
![License](https://img.shields.io/badge/License-GPL--3.0-C9995A?style=flat-square)

</div>

Keep your MacBook lid open for airflow, keyboard, trackpad, speakers, and Touch ID without keeping the built-in screen lit.

`display-handoff` is a lightweight, zero-dependency, open-source macOS utility that disconnects your MacBook's built-in display whenever a physical external monitor is active and restores it as soon as the monitor is unplugged.

## Display behavior

| Connected displays | Built-in display |
| --- | --- |
| Active, awake, non-mirrored physical external monitor | Off |
| Nothing, asleep/inactive/mirrored external, virtual/AirPlay/Sidecar display, or unreadable metadata | On |

External display detection is **fail-closed**. A non-built-in display counts as a usable physical monitor only when all of the following are true:

- It is online, active, and awake (`!CGDisplayIsAsleep`).
- It is not a mirror secondary (`CGDisplayMirrorsDisplay == 0`).
- `CoreDisplay_DisplayCreateInfoDictionary` returns readable metadata with `kCGDisplayIsAirPlay`, `kCGDisplayIsVirtualDevice`, and Sidecar flags all false.

If `CoreDisplay` metadata cannot be read, the display is ignored rather than risking turning off the only visible screen. Virtual-display drivers that report `kCGDisplayIsVirtualDevice` (commonly including DisplayLink setups) are ignored for the same reason. Run `display-handoff status` to verify how your monitor or dock is classified.

## Requirements

- macOS 11 or later (build target; see [Compatibility and limitations](#compatibility-and-limitations))
- Xcode Command Line Tools (`xcode-select --install`) for local compilation

## Install and uninstall

### Install

Clone the repository into a permanent location (for example `~/.local/share/display-handoff`) — the LaunchAgent points directly at the compiled binary inside that folder:

```bash
git clone https://github.com/BigBenPost/display-handoff.git ~/.local/share/display-handoff
cd ~/.local/share/display-handoff
./install.sh
```

What `./install.sh` handles:

- Builds and smoke-tests the freshly compiled binary before touching an existing installation, links `~/.local/bin/display-handoff`, and loads the LaunchAgent.
- Refuses to overwrite unrelated files in `~/.local/bin`, and rolls back to the previous binary, plist, symlink, and service if `launchctl bootstrap` fails.
- Supports verbose LaunchAgent logging via `DISPLAY_HANDOFF_VERBOSE=1 ./install.sh`.

After installing:

- If macOS shows a Login Items notification, allow `display-handoff` under **System Settings → General → Login Items & Extensions**.
- Make sure `~/.local/bin` is on your `PATH`.

### Uninstall

```bash
./uninstall.sh
```

`uninstall.sh` stops the service, verifies that the built-in display is re-enabled, and removes the LaunchAgent, CLI symlink, runtime state (`paused`, `builtin-id`, `watch.lock`), and log files. If `launchctl bootout` fails while the service is still loaded, `uninstall.sh` aborts without deleting the plist or symlink. The source directory stays untouched and can be deleted afterwards.

## CLI usage

| Command | Behavior |
| --- | --- |
| `display-handoff status` | Show daemon status, mode (`auto`/`paused`), and per-display classification |
| `display-handoff pause` | Persist paused mode and re-enable the built-in display |
| `display-handoff resume` | Return to `auto` mode |
| `display-handoff toggle` | Switch between `auto` and `paused` |
| `display-handoff off` | One-shot manual override; refuses unless an active physical external monitor is connected |
| `display-handoff on` | One-shot manual re-enable (temporary while `auto` mode is running; use `pause` to keep it on) |
| `display-handoff watch` | Run the daemon loop (single-instance locked; invoked by the LaunchAgent) |
| `display-handoff --version` | Print the installed version |
| `display-handoff --help` | Print command usage |

## Menu bar & pausing

While running, `display-handoff` displays a menu bar icon reflecting both the current mode and the built-in display state:

| State | Menu bar icon |
| --- | --- |
| Auto mode, built-in display off | `laptopcomputer.slash` (or `display` on macOS 11–12) |
| Auto mode, built-in display on | `laptopcomputer` |
| Paused | `pause.circle` |

Controls:

- **Left-click** — Toggle between `auto` and `paused` mode.
- **Right-click** (or **Control-click**) — Open a status menu showing the current mode, built-in display state, Pause/Resume toggle, and **Quit display-handoff** (which restores the built-in display and exits cleanly without `launchd` respawning it).

Pausing creates `~/Library/Application Support/display-handoff/paused`, and resuming removes it. The running daemon checks that file on every evaluation, so mode changes take effect without a restart and persist across logout and reboot.

While paused, the daemon never turns the built-in display off and **continues retrying re-enable if the built-in display is still off** (including when an external monitor is connected or unplugged).

## How it works

- **Session-scoped display toggling:** Resolves the private CoreGraphics symbol `CGSConfigureDisplayEnabled` dynamically via `dlsym` and commits changes with `.forSession`, so a reboot resets session display state and missing symbols fail gracefully instead of crashing at launch.
- **Single-instance background daemon:** Runs `watch` under an advisory POSIX lock (`watch.lock`) inside an `NSApplication` with `.accessory` activation policy (no Dock icon) so WindowServer display reconfiguration notifications and `NSWorkspace` wake notifications are serviced. On Macs without a built-in display, `watch` logs once and exits cleanly (`0`) so `KeepAlive: { SuccessfulExit: false }` does not spin.
- **Event triggers & settle window:** Evaluates connected displays on reconfiguration events, system/screen wake, and a 3-second polling timer attached to `.common` run-loop modes (keeping polling active even while the menu is open). Transitions require a 2-second settle window.
- **Backoff & recovery pacing:**
  - *Urgent recovery* (no physical external display) retries with capped backoff (2 s up to 10 s) and resets immediately on wake or display changes.
  - *Disable retries* back off from 3 s up to 60 s and require 30 s of stable convergence before resetting backoff so macOS revert loops do not thrash.
- **Built-in display ID cache:** Remembers the last seen built-in display ID at `~/Library/Application Support/display-handoff/builtin-id`, validating `CGDisplayIsBuiltin == 1` and invalidating the cache if Quartz reassigns the ID to an external display.
- **Safe rotating logs:** Writes timestamped logs (`en_US_POSIX`) safely via POSIX `write` (ignoring `ENOSPC`/`EPIPE`) to `~/Library/Logs/display-handoff.log`, rotating at ~2 MiB (keeping `.log.1`). Set `DISPLAY_HANDOFF_VERBOSE=1` to log every evaluation.

## Offline transfer to another Mac

`./package.sh [output.zip]` builds a deterministic source-only zip archive via `git archive` (or an explicit allowlist when run outside Git), excluding `.git`, `.github`, untracked files, and symlinks, with a top-level `display-handoff/` directory. Tagged releases publish the same archive alongside `SHA256SUMS.txt` on [GitHub Releases](https://github.com/BigBenPost/display-handoff/releases).

A prebuilt binary is intentionally not distributed because binaries copied between Macs are quarantined by Gatekeeper, whereas compiling locally with `install.sh` avoids quarantine prompts.

1. Copy the zip to the target Mac and unzip it into a parent directory such as `~/.local/share` (the archive already contains a `display-handoff/` root folder):
   ```bash
   mkdir -p ~/.local/share
   unzip display-handoff-v0.1.0.zip -d ~/.local/share
   ```
2. Compile and install using `bash` (which avoids quarantine blocks on downloaded scripts):
   ```bash
   cd ~/.local/share/display-handoff
   bash install.sh
   ```
3. Verify display classification:
   ```bash
   display-handoff status
   ```

## Recovery

If your external monitor stops displaying an image while the built-in display is off, recover using any of these options (ordered from fastest to most thorough):

1. **Unplug the external monitor cable** — The daemon detects the disconnect and re-enables the built-in display automatically.
2. **Pause over SSH** — Persist paused mode and re-enable the built-in display (the running daemon keeps retrying if the first attempt fails):
   ```bash
   display-handoff pause
   ```
   > **Note:** Bare `display-handoff on` only re-enables the display temporarily while `auto` mode is running; the daemon will turn the built-in display off again after a few seconds unless paused or unloaded.
3. **Unload the daemon over SSH** — Stop the LaunchAgent and re-enable the built-in display:
   ```bash
   launchctl bootout "gui/$(id -u)/local.display-handoff"
   display-handoff on
   ```
4. **Reboot** — Display state is scoped `.forSession` and resets on boot. If the external monitor is still connected at login and `auto` mode is not paused, unplug the monitor or run `display-handoff pause` so the LaunchAgent does not disable the built-in screen again.

## Compatibility and limitations

- **Hardware & macOS coverage:** Tested on Apple Silicon macOS with a USB-C external monitor. Compilation is checked in CI for Swift 5, Swift 6, and the `arm64-apple-macos11.0` deployment target, but older macOS versions (11+) and Intel Macs have not been directly hardware-tested.
- **Private macOS APIs:** Relies on private CoreGraphics / CoreDisplay symbols (`CGSConfigureDisplayEnabled`, `CoreDisplay_DisplayCreateInfoDictionary`), which Apple may change or remove in future macOS releases.
- **Docks, wireless & virtual displays:** AirPlay, Sidecar, KVM switch, and DisplayLink hardware behavior has not been individually verified across devices; check `display-handoff status` when connected.
- **Fullscreen apps:** Fullscreen apps auto-hide the menu bar, so the status icon is visible only on screens where the menu bar is shown.
- **First-launch verification delay:** The very first launch of a freshly compiled binary can take up to ~1–2 minutes while macOS completes initial verification; subsequent restarts take about a second.

## License

Licensed under the [GNU General Public License v3.0](LICENSE).
