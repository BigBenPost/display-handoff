#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Stop the LaunchAgent (restoring the built-in display), remove login registration, and clean up runtime state.
set -euo pipefail

bootout_service() {
    local domain="$1" label="$2"
    if ! launchctl print "$domain/$label" >/dev/null 2>&1; then
        return 0
    fi

    local bootout_err=""
    if ! bootout_err="$(launchctl bootout "$domain/$label" 2>&1)"; then
        if launchctl print "$domain/$label" >/dev/null 2>&1; then
            echo "error: failed to unload $domain/$label: $bootout_err" >&2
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

    echo "error: timed out waiting for $domain/$label to stop; refusing to delete plist or symlink" >&2
    return 1
}

verify_builtin_restored() {
    local bin="$1"
    if [[ ! -x "$bin" ]]; then
        return 0
    fi

    local status_out=""
    if ! status_out="$("$bin" status 2>/dev/null)"; then
        echo "warning: unable to query display status via $bin" >&2
        return 0
    fi

    if grep -Eq '^built-in [0-9]+ disabled' <<< "$status_out"; then
        echo "built-in display is still disabled after stopping daemon; attempting to re-enable..." >&2
        if ! "$bin" on; then
            echo "error: failed to re-enable the built-in display; check display connections or reboot" >&2
            return 1
        fi
        status_out="$("$bin" status 2>/dev/null || true)"
        if grep -Eq '^built-in [0-9]+ disabled' <<< "$status_out"; then
            echo "error: built-in display is still reported disabled after 'display-handoff on'" >&2
            return 1
        fi
    fi
}

remove_cli_link_if_owned() {
    local link="$1" expected_binary="$2"
    if [[ ! -L "$link" ]]; then
        if [[ -e "$link" ]]; then
            echo "note: leaving $link untouched (not a symlink)" >&2
        fi
        return 0
    fi
    local target base
    target="$(readlink "$link")"
    base="$(basename "$target")"
    if [[ "$target" == "$expected_binary" || "$base" == "display-handoff" ]]; then
        rm -f "$link"
    else
        echo "note: leaving $link untouched (points to '$target')" >&2
    fi
}

main() {
    local repo_dir label domain agent link support_dir log repo_binary bin_for_check=""
    repo_dir="$(cd "$(dirname "$0")" && pwd)"
    label="local.display-handoff"
    domain="gui/$(id -u)"
    agent="$HOME/Library/LaunchAgents/$label.plist"
    link="$HOME/.local/bin/display-handoff"
    support_dir="$HOME/Library/Application Support/display-handoff"
    log="$HOME/Library/Logs/display-handoff.log"
    repo_binary="$repo_dir/display-handoff"

    bootout_service "$domain" "$label"

    if [[ -x "$repo_binary" ]]; then
        bin_for_check="$repo_binary"
    elif [[ -L "$link" && -x "$link" ]]; then
        bin_for_check="$link"
    fi
    if [[ -n "$bin_for_check" ]]; then
        verify_builtin_restored "$bin_for_check"
    fi

    rm -f "$agent"
    remove_cli_link_if_owned "$link" "$repo_binary"

    rm -f "$support_dir/paused" "$support_dir/builtin-id" "$support_dir/watch.lock"
    rmdir "$support_dir" 2>/dev/null || true
    rm -f "$log" "$log.1"

    echo "uninstalled; binary and source stay in $repo_dir"
}

if [[ "${BASH_SOURCE[0]:-}" == "$0" ]]; then
    main "$@"
fi
