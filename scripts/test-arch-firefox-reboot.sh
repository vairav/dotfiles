#!/usr/bin/env bash
# Offline test of the Firefox quit before planned reboots in arch-autoupgrade.sh.
# Requires Bash 4+. Uses fakes for pkill, pgrep, systemctl, pacman and sleep, so no
# real process is signaled and no reboot runs. Temp folders are left in place.
set -uo pipefail
script="$(dirname "$0")/../linux/arch-autoupgrade.sh"
work=$(mktemp -d) || exit 1

phase="$work/phase.sh"
: >"$phase"
for fn in firefox_running quit_firefox_for_reboot restore_prev finish_promote rollback; do
  sed -n "/^$fn() {/,/^}/p" "$script" >>"$phase"
done
# shellcheck source=/dev/null
source "$phase"

bin="$work/bin"
mkdir -p "$bin"

cat >"$bin/pkill" <<'EOF'
#!/usr/bin/env bash
printf 'pkill %s\n' "$*" >>"$WORK/events"
if [[ $# -ne 5 || ("$1" != "-TERM" && "$1" != "-KILL") || "$2" != "-u" || "$3" != "$DESK_UID" || "$4" != "-x" ]]; then
  echo "bad pkill args: $*" >>"$WORK/bad"
  exit 9
fi
case "$5" in firefox | firefox-bin) ;; *) echo "bad pkill target: $5" >>"$WORK/bad"; exit 9 ;; esac
if [[ "${STUBBORN:-0}" != "1" || "$1" == "-KILL" ]]; then
  rm -f "$WORK/alive-$5"
fi
exit 0
EOF

cat >"$bin/pgrep" <<'EOF'
#!/usr/bin/env bash
if [[ $# -ne 4 || "$1" != "-u" || "$2" != "$DESK_UID" || "$3" != "-x" ]]; then
  echo "bad pgrep args: $*" >>"$WORK/bad"
fi
name="${@: -1}"
[[ -f "$WORK/alive-$name" ]] && exit 0
exit 1
EOF

cat >"$bin/sleep" <<'EOF'
#!/usr/bin/env bash
printf 'sleep %s\n' "$*" >>"$WORK/events"
exit 0
EOF

cat >"$bin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$WORK/events"
if [[ "${FAIL_ENABLE:-0}" == "1" && "$1" == "enable" ]]; then
  exit 1
fi
exit 0
EOF

cat >"$bin/pacman" <<'EOF'
#!/usr/bin/env bash
printf 'pacman %s\n' "$*" >>"$WORK/events"
if [[ "${FAIL_PACMAN:-0}" == "1" && "$1" == "-U" ]]; then
  exit 1
fi
exit 0
EOF
chmod +x "$bin/pkill" "$bin/pgrep" "$bin/sleep" "$bin/systemctl" "$bin/pacman"
export PATH="$bin:$PATH"

DESK_USER=tester
DESK_UID=4242
DRYRUN=""
NOREBOOT=""
STUBBORN=0
FAIL_ENABLE=0
FAIL_PACMAN=0
BOOT_BAD=0
WORK="$work"
export DESK_USER DESK_UID WORK STUBBORN FAIL_ENABLE FAIL_PACMAN

# shellcheck disable=SC2329 # called from the sourced functions
log() { printf '%s\n' "$*" >>"$WORK/logs"; }
# shellcheck disable=SC2329
alert() { printf 'alert %s\n' "$*" >>"$WORK/alerts"; }
# shellcheck disable=SC2329
ignored_pkgs() { echo linux; }
# shellcheck disable=SC2329
boot_problem() { [[ "$BOOT_BAD" != "1" ]] || echo "bad boot"; }

no_firefox_calls() {
  ! grep -q '^pkill' "$1/events" && ! grep -q '^systemctl reboot$' "$1/events" && [[ -f "$1/alive-firefox" ]]
}

firefox_before_reboot() {
  [[ ! -s "$1/bad" ]] &&
    grep -q '^pkill -TERM -u 4242 -x firefox$' "$1/events" &&
    grep -q '^pkill -TERM -u 4242 -x firefox-bin$' "$1/events" &&
    grep -q '^systemctl reboot$' "$1/events" &&
    [[ "$(awk '/^pkill / {if (!p) p=NR} /^systemctl reboot$/ {r=NR} END {print (p > 0 && r > p)}' "$1/events")" == "1" ]]
}

# A Firefox that does not quit is killed after the whole wait and before the reboot.
killed_last() {
  grep -q 'still running after 60s; killing it' "$1/logs" && [[ ! -e "$1/alive-firefox" ]] &&
    [[ "$(awk '/^sleep 1$/ {s=NR} /^pkill -KILL -u 4242 -x firefox$/ {k=NR} /^systemctl reboot$/ {r=NR} END {print (s > 0 && k > s && r > k)}' "$1/events")" == "1" ]]
}

count_sleeps() { grep -c '^sleep 1$' "$1/events" || true; }

check_case() {
  local kind="$1" dir="$2"
  case "$kind" in
    promote-none)
      [[ ! -s "$dir/bad" ]] && ! grep -q '^pkill' "$dir/events" &&
        grep -q '^systemctl reboot$' "$dir/events" && [[ -f "$dir/state/promote-pending" ]] ;;
    promote-quit)
      firefox_before_reboot "$dir" && [[ "$(count_sleeps "$dir")" == "0" ]] &&
        [[ ! -e "$dir/alive-firefox" && ! -e "$dir/alive-firefox-bin" && -f "$dir/alive-other-user" ]] &&
        ! grep -q '^pkill -KILL' "$dir/events" &&
        grep -q 'Firefox quit after 0s' "$dir/logs" ;;
    bin-only)
      firefox_before_reboot "$dir" && [[ ! -e "$dir/alive-firefox-bin" ]] ;;
    stubborn-promote)
      firefox_before_reboot "$dir" && [[ "$(count_sleeps "$dir")" == "60" ]] &&
        killed_last "$dir" ;;
    noreboot-promote)
      [[ ! -s "$dir/bad" ]] && no_firefox_calls "$dir" &&
        grep -q '^systemctl enable arch-autoupgrade-health.service$' "$dir/events" ;;
    never-touched)
      [[ ! -s "$dir/bad" ]] && no_firefox_calls "$dir" ;;
    rollback-quit)
      [[ ! -s "$dir/bad" ]] && firefox_before_reboot "$dir" &&
        [[ "$(awk '/^pacman -U / {u=NR} /^pkill / {if (!p) p=NR} /^systemctl reboot$/ {r=NR} END {print (u > 0 && p > u && r > p)}' "$dir/events")" == "1" ]] &&
        grep -q 'promotion failed' "$dir/alerts" ;;
    stubborn-rollback)
      [[ ! -s "$dir/bad" ]] && firefox_before_reboot "$dir" && [[ "$(count_sleeps "$dir")" == "60" ]] &&
        killed_last "$dir" ;;
    rollback-noreboot)
      [[ ! -s "$dir/bad" ]] && grep -q '^pacman -U --noconfirm ' "$dir/events" && no_firefox_calls "$dir" ;;
    rollback-failed)
      [[ ! -s "$dir/bad" ]] && grep -q '^pacman -U --noconfirm ' "$dir/events" &&
        [[ -f "$dir/state/promote-pending" ]] && no_firefox_calls "$dir" ;;
    *) return 1 ;;
  esac
}

failed=0
run_case() {
  local name="$1" entry="$2" rc_want="$3" kind="$4"
  local dir="$work/cases/$name"
  mkdir -p "$dir/state"
  printf '6.1\n' >"$dir/state/expect-kernel"
  printf '%s/pkg.pkg.tar.zst\n' "$dir" >"$dir/state/promote-prev"
  : >"$dir/events"; : >"$dir/logs"; : >"$dir/alerts"
  STATE="$dir/state"; WORK="$dir"
  DRYRUN=""; NOREBOOT=""; STUBBORN=0; FAIL_ENABLE=0; FAIL_PACMAN=0; BOOT_BAD=0
  export STATE DRYRUN NOREBOOT
  [[ "$name" == "promote-no-firefox" ]] || touch "$dir/alive-firefox"

  case "$name" in
    promote-quit) touch "$dir/alive-firefox-bin" "$dir/alive-other-user" ;;
    bin-only) touch "$dir/alive-firefox-bin" ;;
    promote-stubborn | stubborn-rollback) STUBBORN=1 ;;
    promote-noreboot | rollback-noreboot) NOREBOOT=1 ;;
    promote-dryrun | rollback-dryrun) DRYRUN=1 ;;
    promote-enable-fails) FAIL_ENABLE=1 ;;
    promote-rollback-fails) BOOT_BAD=1; FAIL_PACMAN=1 ;;
    rollback-failed) FAIL_PACMAN=1 ;;
  esac

  case "$entry" in
    finish_promote) ( finish_promote ) >"$dir/stdout" 2>&1 ;;
    rollback) ( rollback "test health failure" ) >"$dir/stdout" 2>&1 ;;
  esac
  local rc=$?

  if [[ "$rc" == "$rc_want" && ! -s "$dir/bad" ]] && check_case "$kind" "$dir"; then
    echo "PASS $name"
  else
    echo "FAIL $name (rc=$rc, wanted $rc_want)"
    cat "$dir/bad" "$dir/logs" "$dir/stdout" 2>/dev/null
    failed=1
  fi
}

run_case promote-no-firefox finish_promote 0 promote-none
run_case promote-quit finish_promote 0 promote-quit
run_case bin-only finish_promote 0 bin-only
run_case promote-stubborn finish_promote 0 stubborn-promote
run_case promote-noreboot finish_promote 0 noreboot-promote
run_case promote-dryrun finish_promote 0 never-touched
run_case promote-enable-fails finish_promote 1 never-touched
run_case promote-rollback-fails finish_promote 1 never-touched
run_case rollback-quit rollback 0 rollback-quit
run_case stubborn-rollback rollback 0 stubborn-rollback
run_case rollback-noreboot rollback 0 rollback-noreboot
run_case rollback-failed rollback 1 rollback-failed
run_case rollback-dryrun rollback 0 never-touched

echo "temp dir left: $work"
exit "$failed"
