#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Package display-handoff into a reproducible source-only zip archive for offline transfer.
set -euo pipefail

STAGE_DIR=""

cleanup_package() {
    if [[ -n "$STAGE_DIR" ]]; then
        rm -rf "$STAGE_DIR"
    fi
}

main() {
    local repo_dir parent_dir out target prefix="display-handoff"
    repo_dir="$(cd "$(dirname "$0")" && pwd)"
    parent_dir="$(dirname "$repo_dir")"

    out="${1:-display-handoff.zip}"
    case "$out" in
        /*) target="$out" ;;
        *) target="$parent_dir/$out" ;;
    esac

    mkdir -p "$(dirname "$target")"
    rm -f "$target"

    if git -C "$repo_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        if git -C "$repo_dir" ls-files -s | awk '$1 == "120000" { found = 1 } END { exit !found }'; then
            echo "error: refusing to package repository containing tracked symlinks" >&2
            exit 1
        fi
        if ! git -C "$repo_dir" diff --quiet || ! git -C "$repo_dir" diff --cached --quiet; then
            echo "note: working tree has uncommitted changes; packaging committed HEAD only" >&2
        fi
        git -C "$repo_dir" archive --format=zip --prefix="$prefix/" -o "$target" HEAD
    else
        STAGE_DIR="$(mktemp -d)"
        trap cleanup_package EXIT
        mkdir -p "$STAGE_DIR/$prefix/tests"

        local allowlist=(
            "AGENTS.md"
            "CHANGELOG.md"
            "Decision.swift"
            "LICENSE"
            "README.md"
            "VERSION"
            "install.sh"
            "local.display-handoff.plist"
            "main.swift"
            "package.sh"
            "uninstall.sh"
            "tests/test_decision.swift"
            "tests/test_install.sh"
        )

        local rel src
        for rel in "${allowlist[@]}"; do
            src="$repo_dir/$rel"
            if [[ -L "$src" ]]; then
                echo "error: refusing to package symlink: $rel" >&2
                exit 1
            fi
            if [[ ! -f "$src" ]]; then
                echo "error: missing required source file: $rel" >&2
                exit 1
            fi
            cp "$src" "$STAGE_DIR/$prefix/$rel"
            TZ=UTC touch -t 202601010000.00 "$STAGE_DIR/$prefix/$rel"
        done

        (cd "$STAGE_DIR" && zip -q -X -r "$target" "$prefix")
    fi

    echo "packaged: $target"
}

if [[ "${BASH_SOURCE[0]:-}" == "$0" ]]; then
    main "$@"
fi
