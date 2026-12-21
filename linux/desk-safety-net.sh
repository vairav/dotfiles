#!/usr/bin/env bash
#
# Safety net for the EndeavourOS desks (plutus, elite): a machine that freezes
# reboots by itself, and the next boot sends one ntfy line that says why.
# Vairav chose this on 2026-12-20, after plutus froze for almost three hours in
# a kernel RCU stall (labs notes/projects/plutus-freeze-2026-12-20.md). Unsaved
# work is lost in such a reboot, and that is accepted.
#
# RCU (read-copy-update) is the kernel's way of letting readers use shared data
# without locks. A stall means one task or CPU never finished its read section,
# and everything that waits for RCU hangs behind it: on 2026-12-20 that included
# systemd's session setup, so even SSH logins hung.
#
# What --install sets up:
#
# 1. sysctl (/etc/sysctl.d/90-desk-safety-net.conf): a long RCU stall panics the
#    kernel, and a panic reboots after 10 seconds. The kernel prints a stall
#    report 60 seconds into a stall and every 3 minutes after, as two lines (a
#    normal and an expedited report, a few seconds apart; measured on plutus
#    for the stalls of 10-25, 11-25 and 12-20). Both count toward
#    kernel.max_rcu_stall_to_panic, so the 7th report comes 10 minutes into
#    the stall. A stall with no expedited reports reaches 7 after about 19
#    minutes. The kernel keeps the count since boot, so short stalls that
#    cleared by themselves bring the next panic closer. A CPU stuck with
#    interrupts off also shows up as an RCU stall, so this covers soft and hard
#    lockups as well.
#    7.2.9 source: kernel/rcu/tree_stall.h panic_on_rcu_stall(), called from
#    both report paths (tree_stall.h and tree_exp.h).
#
# 2. Hardware watchdog: systemd feeds the board's sp5100_tco timer
#    (/dev/watchdog0) and the board resets itself after 60 seconds without a
#    feed, which covers a full lockup and a panic that hangs instead of
#    rebooting (/etc/systemd/system.conf.d/90-desk-safety-net.conf). Neither the
#    kernel driver nor systemd stops that timer for suspend, and the desks
#    suspend daily (elite in s2idle, where the timer may keep counting). So the
#    sleep services get a drop-in that disarms it before sleep, and refuses to
#    sleep when it stays armed, and arms it again after.
#
# 3. Kernel command line (/etc/kernel/cmdline, written into the boot entries by
#    reinstall-kernels): drops nowatchdog, which turned off the kernel's lockup
#    detectors, and adds efi_pstore.pstore_disable=0, so a panic saves its last
#    kernel messages in firmware storage. systemd-pstore copies them to
#    /var/lib/systemd/pstore at the next boot. Takes effect at the next boot.
#
# 4. The after-boot report (desk-safety-net-report.service): once per boot it
#    looks at why the previous boot ended and sends one ntfy line when that was
#    a panic, a hardware watchdog reset, or a boot that logged RCU stalls. The
#    topic is the one arch-autoupgrade uses (/etc/arch-autoupgrade/ntfy-topic,
#    from the 1Password item bank-sync-ntfy-topic). A line that cannot be sent
#    is kept and tried again 10 minutes later.
#
# Run it on each desk from the dotfiles clone, or copy it over first:
#
#   sudo linux/desk-safety-net.sh --install
#
# Usage:
#   desk-safety-net --install     set everything up (needs a reboot for item 3)
#   desk-safety-net --check       show what is live now and what the next boot gets
#   desk-safety-net --report      the after-boot check (the service runs it)
#   desk-safety-net --report-dry  print the line --report would send, send nothing
#   desk-safety-net --drill       make the next boot send a test line
#   desk-safety-net --sleep-pre | --sleep-post   used by the sleep services
#   desk-safety-net --uninstall   remove it all (the command line again needs a reboot)
#
set -uo pipefail

NAME=desk-safety-net
SELF_INSTALLED=/usr/local/sbin/$NAME
STATE=/var/lib/$NAME
SYSCTL_FILE=/etc/sysctl.d/90-$NAME.conf
SYSTEMD_CONF=/etc/systemd/system.conf.d/90-$NAME.conf
SLEEP_UNITS=(systemd-suspend systemd-hibernate systemd-hybrid-sleep systemd-suspend-then-hibernate)
OLD_SLEEP_HOOK=/usr/lib/systemd/system-sleep/$NAME
UNIT=/etc/systemd/system/$NAME-report.service
CMDLINE=/etc/kernel/cmdline
TOPIC_FILE=/etc/arch-autoupgrade/ntfy-topic
NTFY_URL=https://ntfy.sh
PSTORE_DIR=/var/lib/systemd/pstore
WD=/sys/class/watchdog/watchdog0
WATCHDOG_SEC=60
WDIOF_CARDRESET=32
SAVED_WD=/run/$NAME-watchdog-usec
STALL_RE='rcu_preempt (detected (expedited )?stalls?|self-detected stall)'
DRY=""

log() { echo "[$NAME] $*"; }

need_root() {
  if [[ $EUID -ne 0 ]]; then exec sudo "$0" "$@"; fi
}

manager_watchdog() {
  local args=(org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RuntimeWatchdogUSec)
  if (($#)); then busctl set-property "${args[@]}" t "$1"; else busctl get-property "${args[@]}" | awk '{print $2}'; fi
}

# --- Install ------------------------------------------------------------------

write_sysctl() {
  cat >"$SYSCTL_FILE" <<'EOF'
# Written by desk-safety-net --install (dotfiles linux/desk-safety-net.sh).
# Panic at the 7th RCU stall report, which is 10 minutes into one stall
# (reports at 1, 4, 7 and 10 minutes, a normal and an expedited one each time).
kernel.panic_on_rcu_stall = 1
kernel.max_rcu_stall_to_panic = 7
# Reboot 10 seconds after any panic.
kernel.panic = 10
EOF
  sysctl -q -p "$SYSCTL_FILE"
}

write_watchdog() {
  local u
  mkdir -p "$(dirname "$SYSTEMD_CONF")"
  cat >"$SYSTEMD_CONF" <<EOF
# Written by desk-safety-net --install (dotfiles linux/desk-safety-net.sh).
# systemd feeds the board's hardware watchdog (sp5100_tco), which resets the
# machine after ${WATCHDOG_SEC} seconds without a feed. RebootWatchdogSec limits a
# hanging reboot.
[Manager]
RuntimeWatchdogSec=${WATCHDOG_SEC}s
RebootWatchdogSec=10min
EOF
  rm -f "$OLD_SLEEP_HOOK"
  for u in "${SLEEP_UNITS[@]}"; do
    mkdir -p "/etc/systemd/system/$u.service.d"
    cat >"/etc/systemd/system/$u.service.d/90-$NAME.conf" <<EOF
# Written by desk-safety-net --install (dotfiles linux/desk-safety-net.sh).
# Disarm the hardware watchdog before sleep (no sleep if that fails), arm it after.
[Service]
ExecStartPre=$SELF_INSTALLED --sleep-pre
ExecStopPost=$SELF_INSTALLED --sleep-post
EOF
  done
}

sleep_pre() {
  local usec
  usec="$(manager_watchdog)"
  if [[ -n "$usec" && "$usec" != 0 ]]; then
    echo "$usec" >"$SAVED_WD" || { log "cannot save the watchdog timeout, not sleeping"; return 1; }
    manager_watchdog 0
  fi
  # No device at all is fine. A device that is not plainly inactive is not.
  [[ ! -e "$WD" || "$(cat "$WD/state" 2>/dev/null)" == inactive ]] ||
    { log "watchdog still armed, not sleeping"; return 1; }
}

sleep_post() {
  local i
  [[ -f "$SAVED_WD" ]] || return 0
  for ((i = 0; i < 3; i++)); do
    manager_watchdog "$(cat "$SAVED_WD")"
    if [[ "$(cat "$WD/state" 2>/dev/null)" == active ]]; then rm -f "$SAVED_WD"; return 0; fi
    sleep 2
  done
  log "watchdog did not arm again after sleep"
  return 1
}

# Prints the kernel command line with nowatchdog removed and pstore enabled.
new_cmdline() {
  local word out=()
  for word in $1; do
    [[ "$word" == nowatchdog || "$word" == efi_pstore.pstore_disable=* ]] && continue
    out+=("$word")
  done
  out+=(efi_pstore.pstore_disable=0)
  echo "${out[*]}"
}

# Prints this machine's boot entry files. Fails when there are none.
entries() {
  local esp
  esp="$(bootctl -p 2>/dev/null)" || return 1
  compgen -G "$esp/loader/entries/$(cat /etc/machine-id)-*.conf" || return 1
}

# Prints how many of this machine's boot entries still have nowatchdog or lack
# pstore on their options line. Prints "unknown" when no entry is found.
bad_entries() {
  local f opts n=0 list
  list="$(entries)" || { echo unknown; return; }
  while IFS= read -r f; do
    opts=" $(sed -n 's/^options[[:space:]]*//p' "$f" | tr '\n' ' ') "
    if [[ "$opts" == *" nowatchdog "* || "$opts" != *" efi_pstore.pstore_disable=0 "* ]]; then n=$((n + 1)); fi
  done <<<"$list"
  echo "$n"
}

write_cmdline() {
  [[ -f "$CMDLINE" ]] || { log "no $CMDLINE, kernel command line left as it is"; return 1; }
  local old new
  old="$(tr '\n' ' ' <"$CMDLINE" | sed 's/  */ /g; s/ $//')"
  new="$(new_cmdline "$old")"
  if [[ "$old" != "$new" ]]; then
    [[ -f "$STATE/cmdline.before" ]] || cp -p "$CMDLINE" "$STATE/cmdline.before"
    echo "$new" >"$CMDLINE"
    log "kernel command line: $new"
  fi
  if [[ "$(bad_entries)" == 0 ]]; then
    log "boot entries already have the new command line"
    return 0
  fi
  log "writing it into the boot entries (reinstall-kernels)"
  reinstall-kernels >"$STATE/reinstall-kernels.log" 2>&1 ||
    { log "reinstall-kernels failed, see $STATE/reinstall-kernels.log"; return 1; }
  [[ "$(bad_entries)" == 0 ]] || { log "boot entries still lack the new command line"; return 1; }
}

write_unit() {
  # Type=simple and no wait for the network, so the boot and the login screen
  # never wait for it. send() retries until the network answers.
  cat >"$UNIT" <<EOF
[Unit]
Description=Report why the previous boot ended, if it was a panic, a watchdog reset or an RCU stall
Wants=systemd-pstore.service
After=systemd-pstore.service

[Service]
Type=simple
ExecStart=$SELF_INSTALLED --report
Restart=on-failure
RestartSec=10min

[Install]
WantedBy=multi-user.target
EOF
}

install_all() {
  mkdir -p "$STATE"
  install -m 0755 "$(readlink -f "$0")" "$SELF_INSTALLED"
  local fail=()
  write_sysctl || fail+=(sysctl)
  write_watchdog || fail+=("watchdog config")
  write_unit || fail+=("report unit")
  # This boot needs no report: it predates the safety net.
  [[ -f "$STATE/reported-boot" ]] || cat /proc/sys/kernel/random/boot_id >"$STATE/reported-boot"
  [[ -f "$STATE/pstore-handled" ]] || pstore_records >"$STATE/pstore-handled"
  systemctl daemon-reload
  systemctl enable systemd-pstore.service "$NAME-report.service" || fail+=("enable units")
  # Arm the watchdog now. The systemd config arms it at every boot from now on.
  manager_watchdog "$((WATCHDOG_SEC * 1000000))"
  [[ "$(cat "$WD/state" 2>/dev/null)" == active ]] || fail+=("arm the watchdog")
  write_cmdline || fail+=("boot entries")
  check
  ((${#fail[@]} == 0)) || { log "INSTALL INCOMPLETE: ${fail[*]}"; return 1; }
}

uninstall_all() {
  local u
  manager_watchdog 0
  systemctl disable "$NAME-report.service" 2>/dev/null
  for u in "${SLEEP_UNITS[@]}"; do rm -f "/etc/systemd/system/$u.service.d/90-$NAME.conf"; done
  rm -f "$SYSCTL_FILE" "$SYSTEMD_CONF" "$OLD_SLEEP_HOOK" "$UNIT" "$SELF_INSTALLED" "$SAVED_WD"
  sysctl -q -w kernel.panic_on_rcu_stall=0 kernel.panic=0
  systemctl daemon-reload
  if [[ -f "$STATE/cmdline.before" ]]; then
    cp -p "$STATE/cmdline.before" "$CMDLINE"
    reinstall-kernels >"$STATE/reinstall-kernels.log" 2>&1 || log "reinstall-kernels failed"
  fi
  log "removed; the old kernel command line applies from the next boot"
}

# --- Report after boot --------------------------------------------------------

# Sends one line. Tries for about 5 minutes, because the network can be slow to
# answer right after boot.
send() {
  local i
  log "alert: $1"
  [[ -z "$DRY" ]] || return 0
  [[ -r "$TOPIC_FILE" ]] || { log "no ntfy topic in $TOPIC_FILE"; return 1; }
  for ((i = 0; i < 10; i++)); do
    curl -fsS -m 15 -d "$1" "$NTFY_URL/$(cat "$TOPIC_FILE")" >/dev/null && return 0
    sleep 30
  done
  log "ntfy push failed"
  return 1
}

pstore_records() {
  [[ -d "$PSTORE_DIR" ]] || return 0
  find "$PSTORE_DIR" -type f -name 'dmesg*' 2>/dev/null | sort
}

# Prints the panic message of a pstore record not seen before, or nothing.
pstore_panic() {
  local f
  [[ -f "$STATE/pstore-handled" ]] || : >"$STATE/pstore-handled"
  comm -13 "$STATE/pstore-handled" <(pstore_records) | while IFS= read -r f; do
    grep -h -o -a 'Kernel panic - not syncing: .*' "$f" 2>/dev/null
  done | tail -1 | sed 's/^Kernel panic - not syncing: //; s/[[:space:]]*$//'
}

# Prints the summary for the previous boot, or nothing when it ended normally.
previous_boot_reason() {
  local panic stalls last wd="" ending
  panic="$(pstore_panic)"
  if grep -q -s SP5100 "$WD/identity" && (($(cat "$WD/bootstatus" 2>/dev/null || echo 0) & WDIOF_CARDRESET)); then
    wd=yes
  fi
  if [[ -z "$panic$wd" ]] && ! journalctl -b -1 -n 1 --no-pager -q >/dev/null 2>&1; then
    echo "the previous boot is not in the journal, so it could not be checked"
    return 0
  fi
  stalls="$(journalctl -b -1 -k --no-pager -q -g "$STALL_RE" 2>/dev/null | wc -l)"
  last="$(journalctl -b -1 -k --no-pager -q -o short -g "$STALL_RE" 2>/dev/null | tail -1 | awk '{print $1, $2, $3}')"
  if grep -q -E 'systemd-shutdown|Reached target (System Reboot|System Power Off|System Halt|Power-Off)' \
    < <(journalctl -b -1 --no-pager -q -n 300 2>/dev/null); then
    ending="then shut down cleanly"
  else
    ending="then ended without a clean shutdown (power button or reset)"
  fi

  if [[ "$panic" == "RCU Stall" ]]; then
    echo "rebooted itself after a kernel RCU stall (panic saved in $PSTORE_DIR)${wd:+, the hardware watchdog finished the reset}"
  elif [[ -n "$panic" ]]; then
    echo "rebooted itself after a kernel panic: $panic${wd:+, the hardware watchdog finished the reset}"
  elif [[ -n "$wd" ]]; then
    echo "reset by the hardware watchdog${last:+, the last RCU stall report was at $last}"
  elif ((stalls > 0)); then
    echo "the previous boot logged $stalls RCU stall reports, the last at $last, $ending"
  fi
}

report() {
  mkdir -p "$STATE"
  exec 8>"/run/$NAME-report.lock"
  flock -w 900 8 || { log "another report is running"; return 1; }
  local boot reason
  boot="$(cat /proc/sys/kernel/random/boot_id)"
  if [[ -z "$DRY" && "$(cat "$STATE/reported-boot" 2>/dev/null)" == "$boot" && ! -s "$STATE/unsent" ]]; then
    log "this boot was already checked"
    return 0
  fi
  if [[ -n "$DRY" || "$(cat "$STATE/reported-boot" 2>/dev/null)" != "$boot" ]]; then
    reason="$(previous_boot_reason)"
    local queue="$STATE/unsent"
    if [[ -n "$DRY" ]]; then queue="/run/$NAME-dry"; : >"$queue"; fi
    if [[ -n "$reason" ]]; then echo "WARN $NAME $(hostname): $reason" >>"$queue" || return 1; fi
    if [[ -f "$STATE/drill" ]]; then
      echo "INFO $NAME $(hostname): drill, rebooted on purpose, the after-boot check and ntfy work" >>"$queue" || return 1
    fi
    [[ -n "$reason" ]] || log "the previous boot ended normally"
    if [[ -n "$DRY" ]]; then
      local line
      while IFS= read -r line; do log "would send: $line"; done <"$queue"
      rm -f "$queue"
      return 0
    fi
    rm -f "$STATE/drill"
    echo "$boot" >"$STATE/reported-boot" && pstore_records >"$STATE/pstore-handled" || return 1
  fi
  # Send what is waiting. A line that fails stays for the next try (Restart=on-failure).
  local line
  while [[ -s "$STATE/unsent" ]]; do
    line="$(head -1 "$STATE/unsent")"
    send "$line" || return 1
    sed -i 1d "$STATE/unsent"
  done
  rm -f "$STATE/unsent"
}

# --- Check ----------------------------------------------------------------------

check() {
  local s u
  for s in kernel.panic_on_rcu_stall kernel.max_rcu_stall_to_panic kernel.panic; do
    log "sysctl $s = $(sysctl -n "$s")"
  done
  log "systemd RuntimeWatchdogUSec = $(manager_watchdog) (${WATCHDOG_SEC}000000 when armed)"
  for s in identity state timeout bootstatus; do
    log "watchdog0 $s: $(cat "$WD/$s" 2>/dev/null || echo missing)"
  done
  for u in "${SLEEP_UNITS[@]}"; do
    [[ -f "/etc/systemd/system/$u.service.d/90-$NAME.conf" ]] || log "sleep drop-in MISSING for $u"
  done
  log "this boot's command line has nowatchdog: $(grep -qw nowatchdog /proc/cmdline && echo yes || echo no)"
  log "efi_pstore off in this boot: $(cat /sys/module/efi_pstore/parameters/pstore_disable 2>/dev/null || echo unknown)"
  log "$CMDLINE: $(cat "$CMDLINE" 2>/dev/null)"
  log "boot entries: $(entries | wc -l), still to update: $(bad_entries)"
  log "systemd-pstore: $(systemctl is-enabled systemd-pstore.service 2>&1), report service: $(systemctl is-enabled "$NAME-report.service" 2>&1)"
  log "ntfy topic: $([[ -r "$TOPIC_FILE" ]] && echo present || echo MISSING), unsent lines: $(cat "$STATE/unsent" 2>/dev/null | wc -l)"
}

case "${1:-}" in
  --install) need_root "$@"; install_all ;;
  --uninstall) need_root "$@"; uninstall_all ;;
  --check) need_root "$@"; check ;;
  --report) need_root "$@"; report ;;
  --report-dry) need_root "$@"; DRY=1; report ;;
  --drill) need_root "$@"; mkdir -p "$STATE"; touch "$STATE/drill"; log "the next boot sends a test line" ;;
  --sleep-pre) sleep_pre ;;
  --sleep-post) sleep_post ;;
  *) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
esac
