#!/usr/bin/env bash
# Test the installer's questions: piped into bash with no terminal they must
# take the documented defaults instead of aborting, and on a terminal they must
# still ask and honour the answer.
# A copy of install.sh with its entry point removed runs in a temporary folder,
# detached from the controlling terminal or inside a pty. Nothing is installed.
# shellcheck disable=SC2329  # every case_ function runs through limited()
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
echo "work=$work"
export work

# The harness leaves HOME alone, so a version-manager shim for python3 still
# works here. python3 drives the detach and the pty, and the repo already needs
# it elsewhere.
PY=$(command -v python3 2>/dev/null) || PY=""
if [[ -z $PY ]]; then echo "FAIL python3 is needed to drive this test"; exit 1; fi

# Detaches from the controlling terminal, so /dev/tty cannot be opened.
cat >"$work/no-tty" <<'PYEOF'
import os, sys
os.setsid()
os.execvp(sys.argv[1], sys.argv[1:])
PYEOF
# Runs a command on a pty and feeds it the bytes in $ANSWERS.
cat >"$work/on-pty" <<'PYEOF'
import os, pty, select, sys
answers = os.environ.get("ANSWERS", "")
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], sys.argv[1:])
if answers:
    os.write(fd, answers.encode())
out = b""
while True:
    try:
        ready, _, _ = select.select([fd], [], [], 30)
    except OSError:
        break
    if not ready:
        break
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
os.close(fd)
_, status = os.waitpid(pid, 0)
sys.stdout.write(out.decode("utf-8", "replace"))
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 1)
PYEOF

# A copy of the installer that stops before main and reports what it decided.
# TEST_OS lets the test reach the Linux-only ml4w question on any host.
sed '/^main "\$@"/d' "$root/install.sh" >"$work/harness"
cat >>"$work/harness" <<'EOF'
OS="${TEST_OS:-$OS}"
ask_questions
printf 'RESULT MACHINE_TYPE=[%s] USE_ML4W=[%s] PROFILE=[%s]\n' \
  "$MACHINE_TYPE" "$USE_ML4W" "$PROFILE"
EOF

export work

fail=0
skipped=0
check() { if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
skip() { echo "SKIP $1 (no python3 for the pty)"; skipped=1; }

# A hang would be a failure of its own, so every case has a watchdog.
limited() { # seconds name function
  local secs=$1 name=$2 fn=$3
  "$fn" >"$work/$name.out" 2>&1 &
  local pid=$!
  ( sleep "$secs"; kill -9 "$pid" 2>/dev/null ) &
  local watch=$!
  wait "$pid"; local rc=$?
  kill "$watch" 2>/dev/null
  wait "$watch" 2>/dev/null
  echo "$rc" >"$work/$name.rc"
  return 0
}

# 1. The documented quick start: the script arrives on stdin, so a read there
# meets EOF. No terminal, so the defaults must be used.
case_piped() { cat "$work/harness" | TEST_OS=macos "$PY" "$work/no-tty" bash; }
limited 30 piped case_piped
rc=$(cat "$work/piped.rc")
t=0
[[ $rc == 0 ]] && grep -q 'RESULT MACHINE_TYPE=\[\] USE_ML4W=\[\] PROFILE=\[desktop\]' \
  "$work/piped.out" && grep -q 'no terminal to ask on' "$work/piped.out" && t=1
check "the piped quick start takes the defaults instead of aborting (rc=$rc)" "$t"

# 2. The same, on Linux, where there are two questions.
case_piped_linux() { cat "$work/harness" | TEST_OS=arch "$PY" "$work/no-tty" bash; }
limited 30 piped-linux case_piped_linux
rc=$(cat "$work/piped-linux.rc")
t=0
[[ $rc == 0 ]] && grep -q 'RESULT MACHINE_TYPE=\[\] USE_ML4W=\[no\]' "$work/piped-linux.out" &&
  [[ $(grep -c 'no terminal to ask on' "$work/piped-linux.out") == 2 ]] && t=1
check "both questions fall back to their defaults on Linux (rc=$rc)" "$t"

# 3. Flags and --non-interactive must not ask anything at all.
case_flags() { TEST_OS=macos "$PY" "$work/no-tty" bash "$work/harness" --work </dev/null; }
limited 30 flags case_flags
rc=$(cat "$work/flags.rc")
t=0
[[ $rc == 0 ]] && grep -q 'RESULT MACHINE_TYPE=\[work\]' "$work/flags.out" &&
  ! grep -q 'no terminal to ask on' "$work/flags.out" && t=1
check "--work asks nothing and is not reported as a fallback (rc=$rc)" "$t"

case_quiet() { "$PY" "$work/no-tty" bash "$work/harness" --non-interactive </dev/null; }
limited 30 quiet case_quiet
rc=$(cat "$work/quiet.rc")
t=0
[[ $rc == 0 ]] && grep -q 'RESULT MACHINE_TYPE=\[\]' "$work/quiet.out" &&
  ! grep -q 'no terminal to ask on' "$work/quiet.out" && t=1
check "--non-interactive asks nothing (rc=$rc)" "$t"

case_server() { "$PY" "$work/no-tty" bash "$work/harness" --server </dev/null; }
limited 30 server case_server
rc=$(cat "$work/server.rc")
t=0
[[ $rc == 0 ]] && grep -q 'PROFILE=\[server\]' "$work/server.out" &&
  ! grep -q 'no terminal to ask on' "$work/server.out" && t=1
check "--server skips the machine question (rc=$rc)" "$t"

# 4. On a terminal the answers must still be read from it.
if [[ -n $PY ]]; then
  case_pty() {
    ANSWERS='2
1
' TEST_OS=arch "$PY" "$work/on-pty" bash "$work/harness"
  }
  limited 60 pty case_pty
  rc=$(cat "$work/pty.rc")
  t=0
  [[ $rc == 0 ]] && grep -q 'RESULT MACHINE_TYPE=\[personal\] USE_ML4W=\[yes\]' "$work/pty.out" &&
    ! grep -q 'no terminal to ask on' "$work/pty.out" && t=1
  check "on a terminal the answers are read from it (rc=$rc)" "$t"

  case_pty_default() {
    ANSWERS='

' TEST_OS=arch "$PY" "$work/on-pty" bash "$work/harness"
  }
  limited 60 pty-default case_pty_default
  rc=$(cat "$work/pty-default.rc")
  t=0
  [[ $rc == 0 ]] &&
  grep -q 'RESULT MACHINE_TYPE=\[\] USE_ML4W=\[no\]' "$work/pty-default.out" && t=1
  check "an empty answer on a terminal means the bracketed default (rc=$rc)" "$t"

  case_pty_odd() {
    ANSWERS='9
x
' TEST_OS=arch "$PY" "$work/on-pty" bash "$work/harness"
  }
  limited 60 pty-odd case_pty_odd
  rc=$(cat "$work/pty-odd.rc")
  t=0
  [[ $rc == 0 ]] && grep -q 'RESULT MACHINE_TYPE=\[\] USE_ML4W=\[no\]' "$work/pty-odd.out" && t=1
  check "an unexpected answer still means the default (rc=$rc)" "$t"

  case_pty_eof() {
    ANSWERS=$'\004' TEST_OS=arch "$PY" "$work/on-pty" bash "$work/harness"
  }
  limited 60 pty-eof case_pty_eof
  rc=$(cat "$work/pty-eof.rc")
  t=0
  [[ $rc != 0 ]] && ! grep -q 'RESULT ' "$work/pty-eof.out" &&
    ! grep -q 'no terminal to ask on' "$work/pty-eof.out" && t=1
  check "Ctrl-D at a terminal question stops the run instead of taking defaults (rc=$rc)" "$t"
else
  skip "on a terminal the answers are read from it"
fi

echo "work=$work fail=$fail skipped=$skipped"
exit "$fail"
