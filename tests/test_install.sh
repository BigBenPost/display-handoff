#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "$repo_root/install.sh"

fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

# ---------------------------------------------------------------------------
# 1. LaunchAgent plist serialization (special characters + hardened keys)
# ---------------------------------------------------------------------------
binary="$fixture/café & <handoff> \"test\"/display-handoff"
log="$fixture/café & logs/display-handoff.log"

write_launch_agent "$repo_root/local.display-handoff.plist" "$fixture/agent.plist" "$binary" "$log" "1"

python3 - "$fixture/agent.plist" "$binary" "$log" <<'PY'
import plistlib
import sys
from pathlib import Path

value = plistlib.loads(Path(sys.argv[1]).read_bytes())
assert value["ProgramArguments"] == [sys.argv[2], "watch"], repr(value["ProgramArguments"])
assert value["StandardErrorPath"] == sys.argv[3], repr(value["StandardErrorPath"])
assert value["Label"] == "local.display-handoff", repr(value["Label"])
assert value["KeepAlive"] == {"SuccessfulExit": False}, repr(value["KeepAlive"])
assert value["ExitTimeOut"] == 30, repr(value["ExitTimeOut"])
assert value["ThrottleInterval"] == 10, repr(value["ThrottleInterval"])
assert value["ProcessType"] == "Interactive", repr(value["ProcessType"])
assert value["EnvironmentVariables"]["DISPLAY_HANDOFF_VERBOSE"] == "1", repr(value["EnvironmentVariables"])
print("PASS: plist serialization preserves special characters and hardened LaunchAgent keys")
PY

# ---------------------------------------------------------------------------
# Helper: set up a sandboxed fake HOME + fake repo + mock PATH shims
# ---------------------------------------------------------------------------
setup_sandbox() {
    local name="$1"
    local root="$fixture/$name"
    mkdir -p "$root/home/.local/bin" "$root/home/Library/LaunchAgents" "$root/home/Library/Logs" \
             "$root/home/Library/Application Support/display-handoff" "$root/bin" "$root/repo"

    cp "$repo_root/install.sh" "$repo_root/uninstall.sh" "$repo_root/local.display-handoff.plist" "$repo_root/VERSION" "$root/repo/"
    cp "$repo_root/Decision.swift" "$repo_root/main.swift" "$root/repo/"

    # Mock xcode-select and xcrun
    cat > "$root/bin/xcode-select" <<'SH'
#!/bin/bash
echo "/Library/Developer/CommandLineTools"
SH
    cat > "$root/bin/xcrun" <<'SH'
#!/bin/bash
echo "/usr/bin/swiftc"
SH
    # Mock swiftc that writes a tiny valid script passing --help / --version smoke test
    cat > "$root/bin/swiftc" <<'SH'
#!/bin/bash
out=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-o" ]]; then
        out="$2"
        shift 2
    else
        shift
    fi
done
version="$(tr -d '\r\n' < VERSION)"
cat > "$out" <<BIN
#!/bin/bash
case "\${1:-}" in
  --help) echo "usage: display-handoff [watch|status|pause|resume|toggle|on|off|--version|--help]" ;;
  --version) echo "display-handoff $version" ;;
  *) echo "new-binary-ok" ;;
esac
BIN
chmod +x "$out"
SH
    chmod +x "$root/bin/xcode-select" "$root/bin/xcrun" "$root/bin/swiftc"
    printf '%s\n' "$root"
}

# ---------------------------------------------------------------------------
# 2. install.sh refuses to overwrite an unrelated file in ~/.local/bin
# ---------------------------------------------------------------------------
sb="$(setup_sandbox install-clobber)"
echo "user script" > "$sb/home/.local/bin/display-handoff"
if HOME="$sb/home" PATH="$sb/bin:$PATH" bash "$sb/repo/install.sh" >/dev/null 2>&1; then
    echo "FAIL: install.sh overwrote regular file in ~/.local/bin" >&2
    exit 1
fi
test "$(cat "$sb/home/.local/bin/display-handoff")" = "user script"
echo "PASS: install.sh refuses to overwrite regular file in ~/.local/bin"

# ---------------------------------------------------------------------------
# 3. install.sh rolls back previous binary, plist, symlink, and service when bootstrap fails
# ---------------------------------------------------------------------------
sb="$(setup_sandbox install-rollback)"
echo "old-binary" > "$sb/repo/display-handoff"
chmod +x "$sb/repo/display-handoff"
ln -s "$sb/repo/display-handoff" "$sb/home/.local/bin/display-handoff"
echo "old-plist" > "$sb/home/Library/LaunchAgents/local.display-handoff.plist"
echo "loaded" > "$sb/service-state"
: > "$sb/bootstrap-log"

cat > "$sb/bin/launchctl" <<SH
#!/bin/bash
cmd="\$1"
case "\$cmd" in
  print)
    [[ -f "$sb/service-state" ]] && exit 0 || exit 1
    ;;
  bootout)
    rm -f "$sb/service-state"
    exit 0
    ;;
  bootstrap)
    echo "\$*" >> "$sb/bootstrap-log"
    count=\$(wc -l < "$sb/bootstrap-log" | tr -d ' ')
    if [[ "\$count" == "1" ]]; then
      # First bootstrap (new agent) fails
      exit 1
    fi
    # Second bootstrap (rollback to old agent) succeeds
    echo "loaded" > "$sb/service-state"
    exit 0
    ;;
esac
SH
chmod +x "$sb/bin/launchctl"

if HOME="$sb/home" PATH="$sb/bin:$PATH" BOOTOUT_WAIT_SECONDS=2 bash "$sb/repo/install.sh" >/dev/null 2>&1; then
    echo "FAIL: install.sh should have failed when bootstrap failed" >&2
    exit 1
fi
test "$(cat "$sb/repo/display-handoff")" = "old-binary"
test "$(cat "$sb/home/Library/LaunchAgents/local.display-handoff.plist")" = "old-plist"
test "$(readlink "$sb/home/.local/bin/display-handoff")" = "$sb/repo/display-handoff"
test -f "$sb/service-state"
test "$(wc -l < "$sb/bootstrap-log" | tr -d ' ')" = "2"
echo "PASS: install.sh rolls back binary, plist, symlink, and service on bootstrap failure"

# ---------------------------------------------------------------------------
# 4. uninstall.sh aborts without deleting plist/symlink if bootout fails
# ---------------------------------------------------------------------------
sb="$(setup_sandbox uninstall-bootout-fail)"
echo "plist-data" > "$sb/home/Library/LaunchAgents/local.display-handoff.plist"
ln -s "$sb/repo/display-handoff" "$sb/home/.local/bin/display-handoff"
cat > "$sb/bin/launchctl" <<'SH'
#!/bin/bash
case "$1" in
  print) exit 0 ;;
  bootout) echo "simulated bootout failure" >&2; exit 1 ;;
esac
SH
chmod +x "$sb/bin/launchctl"

if HOME="$sb/home" PATH="$sb/bin:$PATH" BOOTOUT_WAIT_SECONDS=1 bash "$sb/repo/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall.sh succeeded despite bootout failure" >&2
    exit 1
fi
test -f "$sb/home/Library/LaunchAgents/local.display-handoff.plist"
test -L "$sb/home/.local/bin/display-handoff"
echo "PASS: uninstall.sh preserves plist and symlink when bootout fails"

# ---------------------------------------------------------------------------
# 5. uninstall.sh verifies built-in recovery and cleans up paused/state/logs
# ---------------------------------------------------------------------------
sb="$(setup_sandbox uninstall-clean)"
echo "plist-data" > "$sb/home/Library/LaunchAgents/local.display-handoff.plist"
touch "$sb/home/Library/Application Support/display-handoff/paused"
touch "$sb/home/Library/Application Support/display-handoff/builtin-id"
touch "$sb/home/Library/Application Support/display-handoff/watch.lock"
touch "$sb/home/Library/Logs/display-handoff.log"
touch "$sb/home/Library/Logs/display-handoff.log.1"
echo "disabled" > "$sb/builtin-state"

cat > "$sb/repo/display-handoff" <<SH
#!/bin/bash
case "\${1:-}" in
  status)
    echo "mode: auto"
    echo "built-in 1 \$(cat "$sb/builtin-state")"
    ;;
  on)
    echo "enabled" > "$sb/builtin-state"
    echo "built-in enabled"
    ;;
esac
SH
chmod +x "$sb/repo/display-handoff"
ln -s "$sb/repo/display-handoff" "$sb/home/.local/bin/display-handoff"

cat > "$sb/bin/launchctl" <<SH
#!/bin/bash
case "\$1" in
  print) [[ -f "$sb/loaded" ]] && exit 0 || exit 1 ;;
  bootout) rm -f "$sb/loaded"; exit 0 ;;
esac
SH
chmod +x "$sb/bin/launchctl"
touch "$sb/loaded"

HOME="$sb/home" PATH="$sb/bin:$PATH" BOOTOUT_WAIT_SECONDS=2 bash "$sb/repo/uninstall.sh" >/dev/null
test "$(cat "$sb/builtin-state")" = "enabled"
test ! -e "$sb/home/Library/LaunchAgents/local.display-handoff.plist"
test ! -L "$sb/home/.local/bin/display-handoff"
test ! -e "$sb/home/Library/Application Support/display-handoff/paused"
test ! -e "$sb/home/Library/Application Support/display-handoff/builtin-id"
test ! -e "$sb/home/Library/Logs/display-handoff.log"
test ! -e "$sb/home/Library/Logs/display-handoff.log.1"
echo "PASS: uninstall.sh re-enables disabled built-in and cleans up state and logs"

# ---------------------------------------------------------------------------
# 6. package.sh excludes untracked secrets/symlinks and is deterministic
# ---------------------------------------------------------------------------
pkg_repo="$fixture/pkg-repo"
mkdir -p "$pkg_repo/tests"
cp "$repo_root/.gitattributes" "$repo_root/AGENTS.md" "$repo_root/CHANGELOG.md" \
   "$repo_root/Decision.swift" "$repo_root/LICENSE" "$repo_root/README.md" \
   "$repo_root/VERSION" "$repo_root/install.sh" "$repo_root/local.display-handoff.plist" \
   "$repo_root/main.swift" "$repo_root/package.sh" "$repo_root/uninstall.sh" "$pkg_repo/"
cp "$repo_root/tests/test_decision.swift" "$repo_root/tests/test_install.sh" "$pkg_repo/tests/"
mkdir -p "$pkg_repo/.github/workflows"
echo "workflow" > "$pkg_repo/.github/workflows/ci.yml"

git -C "$pkg_repo" init -q
git -C "$pkg_repo" config user.name "Test"
git -C "$pkg_repo" config user.email "test@example.com"
git -C "$pkg_repo" add .
git -C "$pkg_repo" commit -q -m "snapshot"

# Drop untracked secret, backup, binary, and external symlink into working tree
echo "SECRET=1" > "$pkg_repo/.env"
echo "backup" > "$pkg_repo/notes~"
echo "binary" > "$pkg_repo/display-handoff"
echo "outside-secret" > "$fixture/outside.txt"
ln -s "$fixture/outside.txt" "$pkg_repo/leak-link"

bash "$pkg_repo/package.sh" "$fixture/out1.zip" >/dev/null
bash "$pkg_repo/package.sh" "$fixture/out2.zip" >/dev/null

listing="$(unzip -Z1 "$fixture/out1.zip")"
grep -q '^display-handoff/VERSION$' <<< "$listing"
grep -q '^display-handoff/Decision.swift$' <<< "$listing"
grep -q '^display-handoff/main.swift$' <<< "$listing"
if grep -Eq '(\.env|notes~|leak-link|outside\.txt|\.git/|\.github/|/display-handoff$)' <<< "$listing"; then
    echo "FAIL: unexpected file leaked into git archive zip" >&2
    printf '%s\n' "$listing" >&2
    exit 1
fi

sha1="$(shasum -a 256 "$fixture/out1.zip" | awk '{print $1}')"
sha2="$(shasum -a 256 "$fixture/out2.zip" | awk '{print $1}')"
test "$sha1" = "$sha2"
echo "PASS: package.sh excludes untracked/symlinked files and produces deterministic zip"

# Non-git fallback mode
rm -rf "$pkg_repo/.git"
bash "$pkg_repo/package.sh" "$fixture/out-nogit.zip" >/dev/null
listing_nogit="$(unzip -Z1 "$fixture/out-nogit.zip")"
grep -q '^display-handoff/Decision.swift$' <<< "$listing_nogit"
if grep -Eq '(\.env|notes~|leak-link|outside\.txt|\.github/|/display-handoff$)' <<< "$listing_nogit"; then
    echo "FAIL: unexpected file leaked into non-git fallback zip" >&2
    exit 1
fi
echo "PASS: package.sh non-git allowlist excludes untracked files and symlinks"

# ---------------------------------------------------------------------------
# 7. Compiled binary CLI checks (single-instance lock, status PID, pause error, extra args)
# ---------------------------------------------------------------------------
cli_bin="${DISPLAY_HANDOFF_BIN:-}"
if [[ -z "$cli_bin" ]]; then
    cli_bin="$fixture/display-handoff-cli"
    swiftc -swift-version 5 -O "$repo_root/Decision.swift" "$repo_root/main.swift" -o "$cli_bin"
fi

# Reject unexpected extra arguments and unknown commands with exit code 2
for bad_args in "status extra" "unknown-cmd"; do
    set +e
    # shellcheck disable=SC2086
    "$cli_bin" $bad_args >/dev/null 2>&1
    rc=$?
    set -e
    test "$rc" -eq 2
done
echo "PASS: CLI rejects unexpected extra arguments and unknown commands with exit 2"

# Pause fails cleanly when Application Support directory is unwritable
ro_home="$fixture/ro-home"
mkdir -p "$ro_home/Library/Application Support"
chmod 500 "$ro_home/Library/Application Support"
set +e
HOME="$ro_home" "$cli_bin" pause >/dev/null 2>&1
pause_rc=$?
set -e
chmod 700 "$ro_home/Library/Application Support"
test "$pause_rc" -ne 0
echo "PASS: pause exits non-zero when pause file cannot be written"

# Single-instance fcntl lock + status daemon PID reporting
lock_home="$fixture/lock-home"
lock_dir="$lock_home/Library/Application Support/display-handoff"
mkdir -p "$lock_dir"
lock_path="$lock_dir/watch.lock"
python3 - "$lock_path" "$cli_bin" "$lock_home" <<'PY'
import fcntl
import os
import subprocess
import sys

lock_path, cli_bin, lock_home = sys.argv[1:4]
env = os.environ.copy()
env["HOME"] = lock_home

# Hold an exclusive POSIX record lock matching display-handoff's fcntl F_SETLK lock
fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
try:
    fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    # Run from a child process so F_GETLK sees a different process holding the lock
    watch = subprocess.run([cli_bin, "watch"], env=env, capture_output=True, text=True)
    assert watch.returncode != 0, f"expected watch to fail while locked, got {watch.returncode}"
    assert "already running" in watch.stderr, repr(watch.stderr)
    assert str(os.getpid()) in watch.stderr, repr(watch.stderr)

    status = subprocess.run([cli_bin, "status"], env=env, capture_output=True, text=True)
    assert status.returncode == 0, repr(status.stderr)
    assert f"daemon: running (pid {os.getpid()})" in status.stdout, repr(status.stdout)
finally:
    os.close(fd)

status_stopped = subprocess.run([cli_bin, "status"], env=env, capture_output=True, text=True)
assert status_stopped.returncode == 0
assert "daemon: not running" in status_stopped.stdout, repr(status_stopped.stdout)
print("PASS: single-instance watch lock and status daemon PID reporting work")
PY
