#!/usr/bin/env bash
# Test scripts/hypr-zed-tiler.sh: only a window whose CLASS is dev.zed.Zed may
# be toggled, never one that merely carries that text in its title.
# Fakes only: socat replays a fixed event list and hyprctl records what it was
# asked to do. No Hyprland, no real socket traffic.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
script="$root/scripts/hypr-zed-tiler.sh"
work=$(mktemp -d)
echo "work=$work"
mkdir -p "$work/bin" "$work/run/hypr/testsig"
export work

if ! command -v python3 >/dev/null 2>&1; then
  echo "FAIL python3 is needed to create the socket fixture"
  exit 1
fi
# The script insists on a socket at this path. A bound unix socket file outlives
# the process that created it, which is all the check needs.
socket="$work/run/hypr/testsig/.socket2.sock"
python3 -c 'import socket, sys
socket.socket(socket.AF_UNIX, socket.SOCK_STREAM).bind(sys.argv[1])' "$socket" ||
  { echo "FAIL could not create the socket fixture"; exit 1; }
[[ -S $socket ]] || { echo "FAIL the socket fixture is not a socket"; exit 1; }

cat >"$work/bin/socat" <<'EOF'
#!/bin/bash
echo "socat $*" >>"$work/calls"
[[ ${1:-} == -U && ${2:-} == - && ${3:-} == "UNIX-CONNECT:$socket_path" ]] || {
  echo "fake socat: unexpected arguments" >&2; exit 3; }
cat "$EVENTS"
EOF
cat >"$work/bin/hyprctl" <<'EOF'
#!/bin/bash
echo "hyprctl $*" >>"$work/calls"
[[ ${1:-} == dispatch && ${2:-} == togglefloating ]] || {
  echo "fake hyprctl: unexpected arguments" >&2; exit 3; }
# The address form fails when the fixture asks for the fallback path.
[[ ${3:-} == address:* && -n ${FAIL_ADDRESS:-} ]] && exit 1
exit 0
EOF
cat >"$work/bin/sleep" <<'EOF'
#!/bin/bash
echo "sleep $*" >>"$work/calls"
EOF
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"
export socket_path="$socket" XDG_RUNTIME_DIR="$work/run" HYPRLAND_INSTANCE_SIGNATURE=testsig

fail=0
check() { if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
dispatched() { grep -c 'hyprctl dispatch togglefloating' "$work/calls" 2>/dev/null; }

# run <name> <events file> [fail-address]
run() {
  rm -f "$work/calls"
  EVENTS="$work/$1.events"
  FAIL_ADDRESS=${2:-}
  export EVENTS FAIL_ADDRESS
  bash "$script" >"$work/$1.out" 2>&1
  rc=$?
  out=$(cat "$work/$1.out")
  return "$rc"
}

# 1. A window whose TITLE contains the class must be left alone.
cat >"$work/title.events" <<'EOF'
openwindow>>5592a3c01000,2,org.kitty.kitty,vim dev.zed.Zed notes
openwindow>>5592a3c01001,2,kitty,dev.zed.Zed
EOF
run title
t=0
[[ $rc == 0 && $(dispatched) == 0 ]] && ! grep -q 'Tiled Zed window' <<<"$out" && t=1
check "a title that contains the class is not toggled (n=$(dispatched))" "$t"

# 2. A window whose CLASS is Zed is toggled by address, title commas included.
cat >"$work/class.events" <<'EOF'
openwindow>>5592a3c00e80,1,dev.zed.Zed,settings.json, dotfiles
openwindow>>5592a3c00e81,3,dev.zed.Zed,
EOF
run class
t=0
[[ $rc == 0 && $(dispatched) == 2 ]] &&
  grep -q 'togglefloating address:0x5592a3c00e80' "$work/calls" &&
  grep -q 'togglefloating address:0x5592a3c00e81' "$work/calls" &&
  grep -q 'Tiled Zed window: 5592a3c00e80' <<<"$out" && t=1
check "the Zed class is toggled by address, title commas kept out (n=$(dispatched))" "$t"

# 3. The class must match exactly, not as a substring.
cat >"$work/near.events" <<'EOF'
openwindow>>5592a3c02000,1,dev.zed.Zed-helper,title
openwindow>>5592a3c02001,1,xdev.zed.Zed,title
openwindow>>5592a3c02002,1,dev.zed.Zedx,title
EOF
run near
t=0
[[ $rc == 0 && $(dispatched) == 0 ]] && t=1
check "a class that only contains the name is not toggled (n=$(dispatched))" "$t"

# 4. Other events, and a Zed mention in another event, are ignored.
cat >"$work/other.events" <<'EOF'
activewindow>>dev.zed.Zed,settings.json
closewindow>>5592a3c03000
openwindowv2>>5592a3c03001,1,dev.zed.Zed,title
workspace>>2
EOF
run other
t=0
[[ $rc == 0 && $(dispatched) == 0 ]] && t=1
check "only openwindow events are considered (n=$(dispatched))" "$t"

# 5. When the address dispatch fails, the class fallback still runs.
cat >"$work/fallback.events" <<'EOF'
openwindow>>5592a3c04000,1,dev.zed.Zed,title
EOF
run fallback fail-address
t=0
[[ $rc == 0 && $(dispatched) == 2 ]] &&
  grep -q 'togglefloating class:dev.zed.Zed' "$work/calls" && t=1
check "the class fallback runs when the address dispatch fails (n=$(dispatched))" "$t"

# 6. No socket, no socat: the script must refuse to start, as before.
XDG_RUNTIME_DIR="$work/empty-run" bash "$script" >"$work/nosocket.out" 2>&1; rc=$?
t=0
[[ $rc != 0 ]] && grep -q 'Hyprland socket not found' "$work/nosocket.out" && t=1
check "a missing socket still stops the watcher (rc=$rc)" "$t"

echo "work=$work fail=$fail"
exit "$fail"
