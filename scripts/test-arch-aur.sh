#!/usr/bin/env bash
# Offline test of the daily AUR phase. Requires Bash 4+ and jq.
set -uo pipefail
script="$(dirname "$0")/../linux/arch-autoupgrade.sh"
work=$(mktemp -d) || exit 1
export DESK_USER=tester
# Extract just the AUR functions and the daily call, never the root entry point.
sed -n '/^aur_source_hosts()/,/^# Desk-user programs/{ /^# Desk-user programs/!p; }' "$script" > "$work/phase"
{
  echo 'daily() {'
  sed -n '/^  log "AUR apps"$/,/^  local changed /{ /^  local changed /!p; }' "$script"
  echo '}'
} >> "$work/phase"
# shellcheck source=/dev/null
source "$work/phase"
# The sourced daily phase calls these fakes.
# shellcheck disable=SC2329
log() { :; }
# shellcheck disable=SC2329
alert() { echo "$*" >> "$work/$mode.alert"; }
# shellcheck disable=SC2329
runuser() {
  case "$*" in
    *"yay -Qua"*)
      [[ $mode == none ]] && return 0
      echo "one 1 -> 2"
      [[ $mode == list ]] && return 1
      echo "two 1 -> 2"
      ;;
    *"yay -Sua"*) echo "$*" >> "$work/$mode.upgrade" ;;
    *) return 1 ;;
  esac
}
# shellcheck disable=SC2329
curl() {
  case "${!#}" in
    */rpc/*)
      [[ $mode == rpc ]] && return 1
      if [[ $mode == partial ]]; then
        echo '{"results":[{"Name":"one","PackageBase":"base"}]}'
      else
        echo '{"results":[{"Name":"one","PackageBase":"base"},{"Name":"two","PackageBase":"two"}]}'
      fi ;;
    *h=base)
      [[ $mode == timeout ]] && return 28
      [[ $mode == empty ]] && return 0
      echo "pkgbase = base"
      case $mode in
        local) echo 'source = local.patch' ;;
        changed) echo 'source_x86_64 = archive::https://new.example/file' ;;
        *) echo 'source = https://old.example/file' ;;
      esac
      echo "pkgname = one" ;;
    *h=two) printf 'pkgbase = two\nsource = https://old.example/file\npkgname = two\n' ;;
    *) return 1 ;;
  esac
}
failed=0
for mode in timeout list rpc partial empty none good local changed; do
  AUR_HOSTS="$work/$mode"
  mkdir -p "$AUR_HOSTS"
  echo old.example > "$AUR_HOSTS/one"
  problems=()
  # shellcheck disable=SC2034
  AUR_SKIP=()
  daily
  if case $mode in
    good|local) [[ -f "$work/$mode.upgrade" && -f "$AUR_HOSTS/two" ]] ;;
    changed) grep -q -- '--ignore one' "$work/$mode.upgrade" && ! grep -q new.example "$AUR_HOSTS/one" ;;
    none) [[ ! -f "$work/$mode.upgrade" && ${#problems[@]} == 0 ]] ;;
    *) [[ ! -f "$work/$mode.upgrade" && ! -f "$AUR_HOSTS/two" && ${#problems[@]} -gt 0 ]] ;;
  esac; then
    echo "PASS $mode"
  else
    echo "FAIL $mode"
    failed=1
  fi
done
exit "$failed"
