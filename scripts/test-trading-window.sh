#!/usr/bin/env bash
# Test macos/trading-window.sh: the one quit of the day must only close a
# session the agent itself opened, never an app started by hand in the evening.
# Fakes only: pgrep, osascript, open, caffeinate and logger are stubs, so no
# real app, notification or system log is touched. macOS only, like the script.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
script="$root/macos/trading-window.sh"
work=$(mktemp -d)
echo "work=$work"
export HOME="$work/home" XDG_STATE_HOME="$work/state"
mkdir -p "$work/bin" "$HOME" "$XDG_STATE_HOME"
export work

cat >"$work/bin/pgrep" <<'EOF'
#!/bin/bash
echo "pgrep $*" >>"$work/$CASE.calls"
[[ ${1:-} == -f* && ${2:-} == /Applications/* ]] || {
  echo "fake pgrep: unexpected arguments" >&2; exit 3; }
app=${2#/Applications/}
[[ -e "$work/quit-$app" ]] && exit 1        # this app left after its quit
for a in $RUNNING; do [[ $app == "$a" ]] && exit 0; done
exit 1
EOF
cat >"$work/bin/osascript" <<'EOF'
#!/bin/bash
echo "osascript $*" >>"$work/$CASE.calls"
case ${2:-} in
  *"to quit"*)
    app=$(sed -n 's/.*tell application "\([^"]*\)" to quit.*/\1/p' <<<"${2:-}")
    [[ -n $app ]] || { echo "fake osascript: cannot read the app name" >&2; exit 3; }
    : >"$work/quit-$app"
    exit 0 ;;
  *"session is active"*) echo false ;;
  *) exit 0 ;;
esac
EOF
for c in open caffeinate logger; do
  cat >"$work/bin/$c" <<EOF
#!/bin/bash
echo "$c \$*" >>"\$work/\$CASE.calls"
exit 0
EOF
done
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"
export CASE RUNNING

DAY=2026-12-22          # a Tuesday, no holiday entry, closes 16:30
HALF=2026-12-24         # an early-close session, closes 13:30

fail=0
check() { if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
logged() { grep -q -e "$2" "$work/$1.calls" 2>/dev/null; }
quit_count() { grep -c '^osascript .* to quit$' "$work/$1.calls" 2>/dev/null; }

# start CASE TIME [state]
start() {
  CASE=$1
  rm -f "$work/$CASE.calls" "$work"/quit-*
  mkdir -p "$XDG_STATE_HOME/trading-window"
  state_file="$XDG_STATE_HOME/trading-window/last-transition"
  rm -f "$state_file"
  [[ -n ${3:-} ]] && printf '%s\n' "$3" >"$state_file"
  RUNNING="TradingView thinkorswim"
  TW_NOW="$2" bash "$script" >"$work/$CASE.out" 2>&1
  rc=$?
  now_state=""
  [[ -f $state_file ]] && now_state=$(cat "$state_file")
}

# 1. The agent was off all day and its first tick lands in the evening: an app
# the user opened by hand must survive.
start evening "2026-12-22 2130"
t=0
[[ $rc == 0 && $now_state == "$DAY closed" ]] && ! logged evening '^osascript ' && t=1
check "a first tick at 21:30 leaves a manual session alone (rc=$rc state='$now_state')" "$t"

# 2. A stale state from the day before must not count as today's session either.
start stale "2026-12-22 2130" "2026-12-21 closed"
t=0
[[ $rc == 0 && $now_state == "$DAY closed" ]] && ! logged stale '^osascript ' && t=1
check "a stale state from yesterday leaves a manual session alone (rc=$rc)" "$t"

# 3. A session the agent opened at the open still gets its one quit.
start closed "2026-12-22 1635" "$DAY open"
t=0
[[ $rc == 0 && $now_state == "$DAY closed" && $(quit_count closed) == 2 ]] && t=1
check "the agent's own session is quit once at the close (rc=$rc)" "$t"

# 4. After that quit, a later tick does nothing at all.
start again "2026-12-22 2130" "$DAY closed"
t=0
[[ $rc == 0 && $now_state == "$DAY closed" && ! -s "$work/again.calls" ]] && t=1
check "a tick after the close of the day does nothing (rc=$rc)" "$t"

# 5. The open transition still quits and relaunches, and the early close works.
start open "2026-12-22 0805"
t=0
[[ $rc == 0 && $now_state == "$DAY open" && $(quit_count open) == 2 ]] &&
  logged open 'open -a TradingView' && logged open 'open -a thinkorswim' &&
  logged open 'caffeinate -u -t 5' && t=1
check "the open still quits the stale session and relaunches (rc=$rc)" "$t"

start half "2026-12-24 1400" "$HALF open"
t=0
[[ $rc == 0 && $now_state == "$HALF closed" && $(quit_count half) == 2 ]] && t=1
check "an early-close session is quit after its own close (rc=$rc)" "$t"

# 6. A non-market day is untouched whatever the state says.
start saturday "2026-12-26 2130"
t=0
[[ $rc == 0 && -z $now_state && ! -s "$work/saturday.calls" ]] && t=1
check "a Saturday does nothing (rc=$rc)" "$t"

echo "work=$work fail=$fail"
exit "$fail"
