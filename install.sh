#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Build display-handoff, link it into ~/.local/bin, and (re)load its LaunchAgent so it starts at every login.
set -euo pipefail

write_launch_agent() {
    local template="$1" agent="$2" binary="$3" log="$4" verbose_flag="${5:-0}"
    swift - "$template" "$agent" "$binary" "$log" "$verbose_flag" <<'SWIFT'
import Foundation
let args = CommandLine.arguments
let source = try Data(contentsOf: URL(fileURLWithPath: args[1]))
var plist = try PropertyListSerialization.propertyList(from: source, options: [], format: nil) as! [String: Any]
plist["ProgramArguments"] = [args[3], "watch"]
plist["StandardErrorPath"] = args[4]
var env = (plist["EnvironmentVariables"] as? [String: String]) ?? [:]
env["DISPLAY_HANDOFF_VERBOSE"] = args[5]
plist["EnvironmentVariables"] = env
let output = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
try output.write(to: URL(fileURLWithPath: args[2]), options: .atomic)
SWIFT
    /usr/bin/plutil -lint "$agent"
}

check_cli_link_safe() {
    local link="$1" expected_binary="$2"
    if [[ -e "$link" && ! -L "$link" ]]; then
        echo "error: $link exists and is not a symlink; refusing to overwrite" >&2
        return 1
    fi
    if [[ -L "$link" ]]; then
        local target base
        target="$(readlink "$link")"
        base="$(basename "$target")"
        if [[ "$target" != "$expected_binary" && "$base" != "display-handoff" ]]; then
            echo "error: $link points to unrelated target '$target'; refusing to overwrite" >&2
            return 1
        fi
    fi
}

bootout_service() {
    local domain="$1" label="$2"
    if ! launchctl print "$domain/$label" >/dev/null 2>&1; then
        return 0
    fi

    local bootout_err=""
    if ! bootout_err="$(launchctl bootout "$domain/$label" 2>&1)"; then
        if launchctl print "$domain/$label" >/dev/null 2>&1; then
            echo "error: failed to stop existing service $domain/$label: $bootout_err" >&2
            return 1
        fi
    fi

    local wait_seconds="${BOOTOUT_WAIT_SECONDS:-30}" i
    for ((i = 0; i < wait_seconds; i++)); do
        if ! launchctl print "$domain/$label" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done

    echo "error: timed out waiting for existing service $domain/$label to unload" >&2
    return 1
}

smoke_test_binary() {
    local bin="$1" expected_version="$2"
    local help_out version_out
    help_out="$("$bin" --help)"
    if [[ "$help_out" != *"usage: display-handoff"* ]]; then
        echo "error: smoke test failed: unexpected --help output" >&2
        return 1
    fi
    version_out="$("$bin" --version)"
    if [[ "$version_out" != "display-handoff $expected_version" ]]; then
        echo "error: smoke test failed: expected 'display-handoff $expected_version', got '$version_out'" >&2
        return 1
    fi
}

CLEANUP_AGENT=""
CLEANUP_BINARY=""

cleanup_install() {
    if [[ -n "$CLEANUP_AGENT" ]]; then
        rm -f "$CLEANUP_AGENT.new" "$CLEANUP_AGENT.bak"
    fi
    if [[ -n "$CLEANUP_BINARY" ]]; then
        rm -f "$CLEANUP_BINARY.new" "$CLEANUP_BINARY.bak"
    fi
}

main() {
    cd "$(dirname "$0")"

    if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swiftc >/dev/null 2>&1; then
        echo "error: Xcode Command Line Tools not installed; run 'xcode-select --install' and try again" >&2
        exit 1
    fi

    local label="local.display-handoff"
    local binary="$PWD/display-handoff"
    local link="$HOME/.local/bin/display-handoff"
    local agent="$HOME/Library/LaunchAgents/$label.plist"
    local log="$HOME/Library/Logs/display-handoff.log"
    local domain expected_version verbose_flag
    domain="gui/$(id -u)"
    expected_version="$(tr -d '\r\n' < VERSION)"
    verbose_flag="${DISPLAY_HANDOFF_VERBOSE:-0}"

    check_cli_link_safe "$link" "$binary"

    mkdir -p "$HOME/.local/bin" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
    CLEANUP_AGENT="$agent"
    CLEANUP_BINARY="$binary"
    trap cleanup_install EXIT

    swiftc -swift-version 5 -O Decision.swift main.swift -o "$binary.new"
    smoke_test_binary "$binary.new" "$expected_version"
    write_launch_agent "$label.plist" "$agent.new" "$binary" "$log" "$verbose_flag"

    local had_service=0 had_binary=0 had_agent=0 had_link=0 old_link_target=""
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
        had_service=1
    fi
    if [[ -f "$binary" ]]; then
        had_binary=1
        cp -p "$binary" "$binary.bak"
    fi
    if [[ -f "$agent" ]]; then
        had_agent=1
        cp -p "$agent" "$agent.bak"
    fi
    if [[ -L "$link" ]]; then
        had_link=1
        old_link_target="$(readlink "$link")"
    fi

    if (( had_service == 1 )); then
        bootout_service "$domain" "$label"
    fi

    mv -f "$binary.new" "$binary"
    ln -sf "$binary" "$link"
    mv -f "$agent.new" "$agent"

    if ! launchctl bootstrap "$domain" "$agent"; then
        echo "error: launchctl bootstrap failed; rolling back to previous installation" >&2
        if (( had_binary == 1 )); then
            mv -f "$binary.bak" "$binary"
        else
            rm -f "$binary"
        fi
        if (( had_agent == 1 )); then
            mv -f "$agent.bak" "$agent"
        else
            rm -f "$agent"
        fi
        if (( had_link == 1 )); then
            ln -sf "$old_link_target" "$link"
        else
            rm -f "$link"
        fi
        if (( had_service == 1 && had_agent == 1 )); then
            launchctl bootstrap "$domain" "$agent" >/dev/null 2>&1 || \
                echo "warning: failed to re-bootstrap previous service; run 'launchctl bootstrap $domain $agent'" >&2
        fi
        exit 1
    fi

    rm -f "$binary.bak" "$agent.bak"

    echo "installed: $agent"
    echo "log: $log"
    case ":$PATH:" in
        *":$HOME/.local/bin:"*) ;;
        *) echo "note: $HOME/.local/bin is not on your PATH; add it to run 'display-handoff' from a terminal" ;;
    esac
}

if [[ "${BASH_SOURCE[0]:-}" == "$0" ]]; then
    main "$@"
fi
