#!/usr/bin/env bash
#
# Arch auto-upgrade for the EndeavourOS desktops. The Linux counterpart of
# macos/brew-autoupgrade.sh.
#
# A root systemd timer runs this every day at 04:30 Eastern. It may wake a
# sleeping machine, and it holds off sleep while it works.
#
# Daily run (--run):
#   1. Arch news gate. A news item newer than the last one acknowledged can mean
#      a manual step, so the repo upgrade waits and a notification names the
#      item. `arch-autoupgrade --ack-news` releases it.
#   2. pacman -Syu. Packages in IgnorePkg (/etc/pacman.conf) stay where they are.
#   3. Installed AUR apps, through yay as the desktop user (passwordless sudo).
#      An app whose PKGBUILD now downloads from a site it never used before is
#      held back (a hijacked AUR package usually shows up this way) until
#      `arch-autoupgrade --approve-aur <name>`.
#   4. Report: new .pacnew files, a kernel that needs a reboot, programs that
#      need a restart, and held packages that have a newer version waiting.
#
# Alerts: one line per event to ntfy (topic in /etc/arch-autoupgrade/ntfy-topic,
# from a private notification credential), the same path the home-lab
# health checks use. Desktop notifications carry the details.
#
# Held packages (the kernel, NVIDIA and X server set) move only with
# --promote, run by hand. The X server is held with the driver because the
# NVIDIA X driver must accept its driver ABI: xorg-server 26 next to the held
# A mismatched NVIDIA driver and X server can leave the login screen unusable. --promote upgrades
# the whole set and reboots. A boot-time health check reads the logs a minute
# after boot (no login needed, because a broken driver can leave the login
# screen black): driver loaded, no flip timeouts or Xid errors, and the login
# screen's X server started.
# When a user logs in within 30 minutes, it also checks that the desktop shows as
# many monitors as before. Pass: the hold stays in place on the new versions.
# Fail: the previous versions come back from the pacman cache, an alert goes
# out, and the machine reboots again.
#
# Usage:
#   arch-autoupgrade --run        timer entry point
#   arch-autoupgrade --now        same as --run, from a terminal
#   arch-autoupgrade --check      what is pending, timer state, last result
#   arch-autoupgrade --ack-news   accept the current Arch news, then upgrade
#   arch-autoupgrade --promote    upgrade the held set, reboot, health check
#   arch-autoupgrade --promote-to <file>...  move some held packages to these
#                                 signed package files, reboot, health check
#   arch-autoupgrade --health     boot-time check after --promote (systemd)
#   arch-autoupgrade --approve-aur <name>  accept an AUR app's new download site
#   arch-autoupgrade --install    copy to /usr/local/sbin, write units, enable
#   arch-autoupgrade --uninstall  disable and remove units
#
# Drill switches for --health: ARCH_AUTOUPGRADE_DRYRUN=1 prints the rollback
# steps instead of running them, ARCH_AUTOUPGRADE_NOREBOOT=1 runs them but does
# not reboot. With --promote and --promote-to, NOREBOOT=1 installs and checks,
# then leaves the reboot to whoever runs it.
#
set -uo pipefail

SELF_INSTALLED=/usr/local/sbin/arch-autoupgrade
STATE=/var/lib/arch-autoupgrade
UNIT_DIR=/etc/systemd/system
NEWS_URL=https://archlinux.org/feeds/news/
DESK_USER="$(id -nu 1000 2>/dev/null || echo vairav)"
DESK_UID=1000
CONF_DIR=/etc/arch-autoupgrade
TOPIC_FILE=$CONF_DIR/ntfy-topic
NTFY_URL=https://ntfy.sh
AUR_HOSTS=$STATE/aur-hosts
DRYRUN="${ARCH_AUTOUPGRADE_DRYRUN:-}"
NOREBOOT="${ARCH_AUTOUPGRADE_NOREBOOT:-}"

log() { echo "[arch-autoupgrade] $*"; }

need_root() {
  if [[ $EUID -ne 0 ]]; then exec sudo "$0" "$@"; fi
}

# A desktop notification in the desk user's session, if one is running.
notify() {
  local urgency="$1" title="$2" body="$3"
  log "$title: $body"
  [[ -S /run/user/$DESK_UID/bus ]] || return 0
  runuser -u "$DESK_USER" -- env DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$DESK_UID/bus" \
    notify-send -a arch-autoupgrade -u "$urgency" "$title" "$body" 2>/dev/null || true
}

# One short line to ntfy for anything that needs attention. Level is WARN or INFO.
alert() {
  local line
  line="$1 arch-autoupgrade $(hostname): $2"
  log "alert: $line"
  [[ -z "$DRYRUN" ]] || return 0
  [[ -r "$TOPIC_FILE" ]] || { log "no ntfy topic in $TOPIC_FILE, alert not sent"; return 0; }
  curl -fsS -m 15 -d "$line" "$NTFY_URL/$(cat "$TOPIC_FILE")" >/dev/null || log "ntfy push failed"
}

hypr_env() {
  local sig
  sig="$(ls -t /run/user/$DESK_UID/hypr 2>/dev/null | head -1)"
  [[ -n "$sig" ]] || return 1
  echo "XDG_RUNTIME_DIR=/run/user/$DESK_UID HYPRLAND_INSTANCE_SIGNATURE=$sig"
}

monitor_count() {
  local envs
  envs="$(hypr_env)" || { echo 0; return; }
  runuser -u "$DESK_USER" -- env $envs hyprctl -j monitors 2>/dev/null | jq 'length' 2>/dev/null || echo 0
}

ignored_pkgs() {
  sed -n 's/^IgnorePkg *= *//p' /etc/pacman.conf | tr ' ' '\n' | sed '/^$/d'
}

# --- Arch news gate ----------------------------------------------------------

# Prints "epoch<TAB>title" for each item in the feed, newest first.
news_items() {
  curl -fsS -m 30 "$NEWS_URL" | tr -d '\n' | grep -o '<item>.*' | sed 's#</item>#&\n#g' |
    while IFS= read -r item; do
      local title date
      title="$(sed -n 's#.*<title>\([^<]*\)</title>.*#\1#p' <<<"$item")"
      date="$(sed -n 's#.*<pubDate>\([^<]*\)</pubDate>.*#\1#p' <<<"$item")"
      if [[ -n "$title" && -n "$date" ]]; then
        printf '%s\t%s\n' "$(date -d "$date" +%s)" "$title"
      fi
    done
}

# Prints the titles of news items newer than the last acknowledged one.
# Fails when the feed cannot be read.
unread_news() {
  local items acked
  items="$(news_items)" && [[ -n "$items" ]] || return 1
  acked="$(cat "$STATE/news-ack" 2>/dev/null || echo 0)"
  awk -F'\t' -v a="$acked" '$1 > a {print $2}' <<<"$items" | sed 's/&gt;/>/g; s/&lt;/</g; s/&amp;/\&/g'
}

# Returns 0 when the upgrade may go ahead.
news_gate() {
  local unread
  if ! unread="$(unread_news)"; then
    log "news feed unreachable, going ahead without the news check"
    return 0
  fi
  [[ -z "$unread" ]] && return 0
  notify critical "Arch news before upgrading" \
    "$(head -3 <<<"$unread" | tr '\n' ' ')Read it, then run: arch-autoupgrade --ack-news"
  alert WARN "upgrade waits for Arch news: $(head -1 <<<"$unread")"
  return 1
}

ack_news() {
  local newest
  newest="$(news_items | head -1 | cut -f1)"
  [[ -n "$newest" ]] || { log "news feed unreachable, news not acknowledged"; return 1; }
  echo "$newest" >"$STATE/news-ack"
  log "news acknowledged up to $(date -d "@$newest" '+%Y-%m-%d %H:%M')"
}

# --- AUR download sites -------------------------------------------------------

# Prints "name<TAB>host" for every download host in the AUR's current .SRCINFO
# of the given packages. The .SRCINFO has the variables already expanded.
aur_source_hosts() {
  (($#)) || return 0
  local query packages name base metadata failed=0
  query="$(printf '&arg[]=%s' "$@" | sed 's/+/%2B/g')"
  packages=$(curl -gfsS -m 30 "https://aur.archlinux.org/rpc/v5/info?${query#&}" |
    jq -er '.results[] | "\(.Name) \(.PackageBase)"') || return 1
  # The RPC can omit a package. Check every requested name, including split
  # packages. Seeding can still use valid rows from other foreign packages.
  for name in "$@"; do
    [[ "$name" =~ ^[a-zA-Z0-9@_+][a-zA-Z0-9@_+.-]*$ ]] || return 1
    base=$(awk -v n="$name" '$1 == n {print $2}' <<< "$packages")
    if [[ ! "$base" =~ ^[a-zA-Z0-9@_+.-]+$ || "$base" == null ]] ||
      ! metadata=$(curl -fsS -m 30 "https://aur.archlinux.org/cgit/aur.git/plain/.SRCINFO?h=${base//+/%2B}") ||
      ! grep -Fxq "pkgbase = $base" <<< "$metadata" ||
      ! grep -Fxq "pkgname = $name" <<< "$metadata"; then
      failed=1
      continue
    fi
    # A valid local-only source list has no remote hosts.
    awk -v name="$name" '
      $1 ~ /^source(_[a-z0-9_]+)?$/ && $2 == "=" && match($0, "://[^/]+") {
        host = substr($0, RSTART + 3, RLENGTH - 3)
        sub(/^.*@/, "", host)
        print name "\t" host
      }' <<< "$metadata" | sort -u || return 1
  done
  return "$failed"
}

# Records today's download hosts for AUR packages that have no record yet.
seed_aur_hosts() {
  mkdir -p "$AUR_HOSTS"
  local missing=() name host
  for name in $(pacman -Qmq); do [[ -f "$AUR_HOSTS/$name" ]] || missing+=("$name"); done
  ((${#missing[@]})) || return 0
  aur_source_hosts "${missing[@]}" | while IFS=$'\t' read -r name host; do
    echo "$host" >>"$AUR_HOSTS/$name"
  done
  log "recorded AUR download sites for up to ${#missing[@]} packages"
}

# Fills AUR_SKIP with the given AUR packages whose download hosts include one
# that package never used before. Alerts once per package and new host set.
AUR_SKIP=()
check_aur_hosts() {
  local name host new
  local -A newhosts=()
  mkdir -p "$AUR_HOSTS"
  while IFS=$'\t' read -r name host; do
    [[ -n "$name" && -f "$AUR_HOSTS/$name" ]] || continue   # first sight: recorded after the upgrade
    grep -qxF "$host" "$AUR_HOSTS/$name" || newhosts[$name]+="$host "
  done <<< "$1"
  for name in "${!newhosts[@]}"; do
    new="${newhosts[$name]% }"
    AUR_SKIP+=("$name")
    if [[ "$(cat "$AUR_HOSTS/$name.alerted" 2>/dev/null)" != "$new" ]]; then
      echo "$new" >"$AUR_HOSTS/$name.alerted"
      alert WARN "AUR $name held back, now downloads from $new. Approve: arch-autoupgrade --approve-aur $name"
    fi
  done
}

# After a good AUR step, adds the hosts of the packages that were upgraded.
record_aur_hosts() {
  local name host skip=" ${AUR_SKIP[*]} "
  mkdir -p "$AUR_HOSTS"
  while IFS=$'\t' read -r name host; do
    [[ -n "$name" ]] || continue
    [[ "$skip" == *" $name "* ]] && continue
    grep -qxF "$host" "$AUR_HOSTS/$name" 2>/dev/null || echo "$host" >>"$AUR_HOSTS/$name"
  done <<< "$1"
}

approve_aur() {
  local name="$1" host
  [[ -n "$name" ]] || { log "usage: arch-autoupgrade --approve-aur <name>"; exit 2; }
  mkdir -p "$AUR_HOSTS"
  aur_source_hosts "$name" | while IFS=$'\t' read -r _ host; do
    grep -qxF "$host" "$AUR_HOSTS/$name" 2>/dev/null || { echo "$host" >>"$AUR_HOSTS/$name"; log "$name: approved $host"; }
  done
  rm -f "${AUR_HOSTS:?}/${name:?}.alerted"
}

# Capture the producers' exit status before consuming their output. Only
# record the hosts that passed this check, without fetching them again.
upgrade_aur() {
  local pending hosts pending_aur=() ignore_arg=()
  if ! pending=$(runuser -u "$DESK_USER" -- env HOME="/home/$DESK_USER" yay -Qua |
      awk 'NF {print $1}'); then
    problems+=("AUR upgrade deferred because the update list failed")
    alert WARN "AUR upgrade deferred because the update list failed"
    return 0
  fi
  [[ -n "$pending" ]] || return 0
  mapfile -t pending_aur <<< "$pending"
  if ! hosts=$(aur_source_hosts "${pending_aur[@]}"); then
    problems+=("AUR upgrade deferred because source metadata could not be verified")
    alert WARN "AUR upgrade deferred because source metadata could not be verified"
    return 0
  fi
  check_aur_hosts "$hosts"
  if ((${#AUR_SKIP[@]})); then
    ignore_arg=(--ignore "$(IFS=,; echo "${AUR_SKIP[*]}")")
    problems+=("AUR apps held back for a new download site: ${AUR_SKIP[*]}")
  fi
  if runuser -u "$DESK_USER" -- env HOME="/home/$DESK_USER" \
      yay -Sua --noconfirm --answerclean None --answerdiff None --answeredit None --removemake "${ignore_arg[@]}"; then
    record_aur_hosts "$hosts"
  else
    problems+=("an AUR app failed to build or install")
    alert WARN "an AUR app failed to build or install. journalctl -u arch-autoupgrade"
  fi
}

# Desk-user programs still running files that an upgrade replaced.
needs_restart() {
  local maps pid
  for maps in $(grep -l -s -E ' /usr/.* \(deleted\)$' /proc/[0-9]*/maps); do
    pid="${maps#/proc/}"; pid="${pid%/maps}"
    [[ "$(stat -c %u "/proc/$pid" 2>/dev/null)" == "$DESK_UID" ]] && cat "/proc/$pid/comm" 2>/dev/null
  done | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# sshd's listener keeps running the binary it started with. Since OpenSSH 9.8 it
# starts a separate per-login program (sshd-session, and sshd-auth since 10.0),
# so after an upgrade an old listener starts new helpers it may not speak with,
# and new logins can fail until sshd restarts (Arch news, 2024-07-01). A restart
# keeps every open session, because Arch's sshd.service uses KillMode=process.
# The pacman hook written by --install restarts it after each openssh upgrade;
# this catches a listener that is stale anyway (an upgrade from before the hook,
# or one the hook missed) and restarts it.
restart_stale_sshd() {
  local pid
  if ! systemctl is-active --quiet sshd.service; then
    if systemctl is-enabled --quiet sshd.service 2>/dev/null; then
      problems+=("sshd is enabled but not running")
      alert WARN "sshd is enabled but not running. journalctl -u sshd"
    fi
    return 0
  fi
  pid="$(systemctl show -p MainPID --value sshd.service)"
  [[ -n "$pid" && "$pid" != 0 ]] || return 0
  grep -q -s -E ' /usr/.*sshd[^ ]* \(deleted\)$' "/proc/$pid/maps" || return 0
  log "sshd runs a replaced binary (openssh was upgraded under it), restarting it"
  if sshd -t && systemctl try-restart sshd.service; then
    log "sshd restarted"
  else
    problems+=("sshd runs a replaced binary and did not restart")
    alert WARN "sshd runs a replaced binary and did not restart. sshd -t; journalctl -u sshd"
  fi
}

# --- Daily run ----------------------------------------------------------------

# The catch-up run after a machine was off (Persistent=true) can start before DNS
# answers, even after network-online.target: on 2026-12-19 both desks failed every
# mirror with "Could not resolve host" seconds after boot. Wait about 5 minutes.
wait_for_dns() {
  local i
  for ((i = 0; i < 30; i++)); do
    getent hosts archlinux.org >/dev/null 2>&1 && return 0
    sleep 10
  done
  return 1
}

run() {
  exec 9>/run/arch-autoupgrade.lock
  flock -n 9 || { log "another run is in progress"; exit 0; }
  mkdir -p "$STATE"
  touch "$STATE/run-start"
  local log_start problems=()
  log_start=$(($(wc -l </var/log/pacman.log) + 1))

  if [[ -f "$STATE/history" && "$STATE/history" -nt "$STATE/last-good" ]]; then
    notify critical "Held packages were rolled back" "$(tail -1 "$STATE/history")"
  fi

  if ! wait_for_dns; then
    log "no DNS after about 5 minutes, nothing upgraded; the next timer run tries again"
    exit 1
  fi

  if ! news_gate; then
    log "repo upgrade held for Arch news"
    exit 0
  fi

  log "pacman -Syu"
  if ! pacman -Syu --noconfirm; then
    notify critical "Upgrade failed" "pacman -Syu failed on $(hostname). Nothing after it ran. Check: journalctl -u arch-autoupgrade"
    alert WARN "pacman -Syu failed, nothing upgraded. journalctl -u arch-autoupgrade"
    exit 1
  fi

  log "AUR apps"
  upgrade_aur

  local changed pacnew held new_held
  changed=$(tail -n +"$log_start" /var/log/pacman.log | grep -c -E '\[ALPM\] (upgraded|installed|downgraded)')
  pacnew="$(find /etc -name '*.pacnew' -newer "$STATE/run-start" 2>/dev/null | tr '\n' ' ')"
  [[ -n "$pacnew" ]] && problems+=("new config files to merge: $pacnew")
  [[ -d "/usr/lib/modules/$(uname -r)" ]] || problems+=("a new kernel is installed, reboot to use it")
  local restart
  restart_stale_sshd
  restart="$(needs_restart)"
  [[ -n "$restart" ]] && problems+=("restart to finish: $restart")

  held="$(pacman -Qu 2>/dev/null | grep '\[ignored\]' | awk '{print $1, $4}' | sort)"
  new_held="$(comm -13 <(sort "$STATE/held-notified" 2>/dev/null) <(echo "$held") | sed '/^$/d')"
  if [[ -n "$new_held" ]]; then
    echo "$held" >"$STATE/held-notified"
    notify normal "Held packages have a new version" \
      "$(tr '\n' ',' <<<"$new_held" | sed 's/,$//'). Check the release notes, then at the desk: arch-autoupgrade --promote"
    alert INFO "held packages have a new version: $(tr '\n' ',' <<<"$new_held" | sed 's/,$//')"
  fi

  date +%s >"$STATE/last-good"
  if ((${#problems[@]})); then
    notify normal "Upgrade done with notes" "$changed packages changed. $(printf '%s. ' "${problems[@]}")"
  else
    notify low "Upgrade done" "$changed packages changed on $(hostname)."
  fi
}

# --- Held set: promote and health check ---------------------------------------

# Copies the package file of each named installed package into $STATE/prev, so
# a rollback does not depend on the pacman cache, and records the DKMS modules
# that the running kernel has. Fails, naming the packages, when one is not
# installed or has no cached copy.
save_prev() {
  local pkg ver file missing=()
  rm -rf "${STATE:?}/prev.new"
  mkdir -p "$STATE/prev.new"
  for pkg in "$@"; do
    ver="$(pacman -Q "$pkg" 2>/dev/null | awk '{print $2}')"
    if [[ -z "$ver" ]]; then missing+=("$pkg (not installed)"); continue; fi
    file="$(ls /var/cache/pacman/pkg/"$pkg-$ver"-*.pkg.tar.zst 2>/dev/null | head -1)"
    if [[ -z "$file" ]] || [[ "$(pacman -Qp "$file" 2>/dev/null)" != "$pkg $ver" ]] ||
      ! cp "$file" "$STATE/prev.new/"; then
      missing+=("$pkg $ver")
    fi
  done
  if ((${#missing[@]})); then
    log "not promoting: nothing to roll back to for: ${missing[*]}"; return 1
  fi
  if ! dkms_installed "$(uname -r)" >"$STATE/prev.new/dkms-expect"; then
    log "not promoting: dkms status failed"; return 1
  fi
  if grep -q -- '-dkms$' < <(ignored_pkgs) && [[ ! -s "$STATE/prev.new/dkms-expect" ]]; then
    log "not promoting: a DKMS package is held, but dkms lists no module for $(uname -r)"; return 1
  fi
  rm -rf "${STATE:?}/prev" && mv "$STATE/prev.new" "$STATE/prev" || { log "not promoting: could not save $STATE/prev"; return 1; }
  find "$STATE/prev" -name '*.pkg.tar.zst' | sort >"$STATE/promote-prev" || return 1
  monitor_count >"$STATE/expect-monitors"
  log "previous versions saved, expecting $(cat "$STATE/expect-monitors") monitors after reboot"
}

# Prints the DKMS module names installed for one kernel.
dkms_installed() {
  command -v dkms >/dev/null || return 0
  dkms status -k "$1" | awk -F'[/,]' '/: installed/ {print $1}' | sort -u
}

# Prints why the next boot would fail, or nothing: the kernel of the installed
# linux package lacks a DKMS module that the running kernel had (recorded before
# pacman ran), or its boot entry, kernel or initramfs is missing from the boot
# partition. A missing NVIDIA module means a black screen after the reboot.
boot_problem() {
  local k m esp id
  k="$(pacman -Ql linux 2>/dev/null | sed -n 's#^linux /usr/lib/modules/\([^/]*\)/vmlinuz$#\1#p')"
  [[ -n "$k" ]] || { echo "cannot tell which kernel the linux package installs"; return; }
  echo "$k" >"$STATE/expect-kernel"
  for m in $(cat "$STATE/prev/dkms-expect" 2>/dev/null); do
    grep -q ': installed' < <(dkms status -m "$m" -k "$k" 2>/dev/null) || echo "DKMS module $m missing for $k"
  done
  esp="$(bootctl -p 2>/dev/null)" || { echo "cannot find the boot partition"; return; }
  id="$(cat /etc/machine-id)"
  [[ -s "$esp/loader/entries/$id-$k.conf" ]] || echo "no boot entry for $k"
  [[ -s "$esp/$id/$k/linux" && -s "$esp/$id/$k/initrd" ]] || echo "no kernel or initramfs for $k in $esp"
}

# Rolls back to the saved packages. Fails when pacman fails or the restored
# kernel would not boot.
restore_prev() {
  local prev=() bad
  mapfile -t prev <"$STATE/promote-prev"
  ((${#prev[@]})) || return 1
  pacman -U --noconfirm "${prev[@]}" || return 1
  bad="$(boot_problem)"
  [[ -z "$bad" ]] || { log "after the rollback: $bad"; return 1; }
}

# True while the desktop user's firefox or firefox-bin process is still alive.
firefox_running() {
  pgrep -u "$DESK_UID" -x firefox >/dev/null 2>&1 ||
    pgrep -u "$DESK_UID" -x firefox-bin >/dev/null 2>&1
}

# End Firefox of the desktop user before the desktop goes away. Otherwise the
# desktop closes its windows one by one, and only the last one comes back.
# SIGTERM is a clean quit from Firefox 163 on. The next start then shows the
# windows only with browser.startup.page=3 ("Open previous windows and tabs").
# Up to 162 SIGTERM ends Firefox at once, and the next start recovers every
# window by itself. A page that asks "Leave page?" stops the clean quit, so after
# 60 s Firefox is killed: its saved session still has every window. Returns 0
# either way, so Firefox never blocks a planned reboot. Called only right before
# systemctl reboot.
quit_firefox_for_reboot() {
  if ! firefox_running; then
    return 0
  fi
  log "asking Firefox of $DESK_USER (uid $DESK_UID) to quit: SIGTERM to firefox and firefox-bin before reboot"
  pkill -TERM -u "$DESK_UID" -x firefox 2>/dev/null || true
  pkill -TERM -u "$DESK_UID" -x firefox-bin 2>/dev/null || true
  local waited=0
  while ((waited < 60)) && firefox_running; do
    sleep 1
    waited=$((waited + 1))
  done
  if firefox_running; then
    log "Firefox of $DESK_USER (uid $DESK_UID) still running after 60s; killing it so its saved session keeps every window, then rebooting as planned"
    pkill -KILL -u "$DESK_UID" -x firefox 2>/dev/null || true
    pkill -KILL -u "$DESK_UID" -x firefox-bin 2>/dev/null || true
  else
    log "Firefox quit after ${waited}s"
  fi
  return 0
}

# After the held set changed: roll back at once if the next boot would fail,
# else reboot into the health check.
finish_promote() {
  local bad
  bad="$(boot_problem | tr '\n' ';' | sed 's/;$//')"
  if [[ -n "$bad" ]]; then
    log "the next boot would fail: $bad"
    if [[ -n "$DRYRUN" ]]; then log "[dry-run] would roll back without a reboot"; return 1; fi
    ignored_pkgs | xargs pacman -Q 2>/dev/null >>"$STATE/known-bad"
    if ! restore_prev; then
      echo "$(date '+%F %T') rollback FAILED before reboot: $bad" >>"$STATE/history"
      alert WARN "promotion check failed ($bad) and the rollback failed, do not reboot. pacman -U $STATE/prev/*.zst"
      exit 1
    fi
    echo "$(date '+%F %T') rolled back before reboot: $bad" >>"$STATE/history"
    alert WARN "promotion rolled back before reboot: $bad"
    exit 1
  fi
  if [[ -n "$DRYRUN" ]]; then log "[dry-run] next boot looks good ($(cat "$STATE/expect-kernel")), would reboot for the health check"; return 0; fi
  if ! touch "$STATE/promote-pending" || ! systemctl enable arch-autoupgrade-health.service; then
    alert WARN "promotion installed but the health check could not be set up, not rebooting"
    exit 1
  fi
  if [[ -n "$NOREBOOT" ]]; then
    log "installed and checked, the health check runs at the next boot; reboot skipped (ARCH_AUTOUPGRADE_NOREBOOT)"
    return 0
  fi
  log "rebooting for the health check"
  quit_firefox_for_reboot
  systemctl reboot
}

# Promotions take the daily run's lock, so the timer cannot run in between, and
# install through a private copy of pacman.conf whose IgnorePkg line leaves out
# only the given packages (all of them when none are given). The live
# pacman.conf is never edited.
PROMOTE_CONF=/run/arch-autoupgrade-promote.conf
promote_lock() {
  exec 9>/run/arch-autoupgrade.lock
  flock -n 9 || { log "another run is in progress"; exit 1; }
  if [[ -f "$STATE/promote-pending" ]]; then
    log "a promotion is waiting for its health check, not starting another"; exit 1
  fi
}

write_promote_conf() {
  local keep=() pkg lift=" $* "
  if (($#)); then
    for pkg in $(ignored_pkgs); do [[ "$lift" == *" $pkg "* ]] || keep+=("$pkg"); done
  fi
  sed '/^IgnorePkg/d' /etc/pacman.conf >"$PROMOTE_CONF"
  if ((${#keep[@]})); then
    # IgnorePkg belongs in [options], the first section.
    sed -i "0,/^\[options\]/s//[options]\nIgnorePkg = ${keep[*]}/" "$PROMOTE_CONF"
  fi
}

promote() {
  mkdir -p "$STATE"
  promote_lock
  local pkgs
  pkgs="$(ignored_pkgs)"
  [[ -n "$pkgs" ]] || { log "nothing is held in /etc/pacman.conf"; exit 0; }
  pacman -Sy >/dev/null
  # shellcheck disable=SC2337,SC2086 # pacman's exit status counts here, and its few lines never hit SIGPIPE
  if ! pacman -Qu $pkgs 2>/dev/null | grep -q .; then
    log "the held packages have no newer version"; exit 0
  fi
  # Held packages that are not installed have nothing to roll back to.
  # shellcheck disable=SC2086,SC2046
  save_prev $(pacman -Qq $pkgs 2>/dev/null) || exit 1
  write_promote_conf
  if ! pacman --config "$PROMOTE_CONF" -Syu --noconfirm; then
    log "upgrade failed. Check pacman -Q $pkgs against $STATE/promote-prev"; exit 1
  fi
  finish_promote
}

# Moves some held packages to the given package files (for example a later
# point release of the held kernel from the Arch Linux Archive, with its .sig
# file next to it) and leaves the rest of the held set held where it is. The
# files are copied to a root-owned folder, and each copy's signature must check
# out. Same rollback and health check as --promote.
promote_to() {
  (($#)) || { log "usage: arch-autoupgrade --promote-to <package file>..."; exit 2; }
  mkdir -p "$STATE"
  promote_lock
  local f s name names=() files=() held
  held=" $(ignored_pkgs | tr '\n' ' ') "
  rm -rf "${STATE:?}/stage" && install -d -m 0700 "$STATE/stage"
  for f in "$@"; do
    [[ -f "$f" && -f "$f.sig" ]] || { log "not promoting: need $f and $f.sig"; exit 1; }
    s="$STATE/stage/$(basename "$f")"
    cp "$f" "$s" && cp "$f.sig" "$s.sig" || { log "not promoting: could not copy $f"; exit 1; }
    pacman-key --verify "$s.sig" "$s" >/dev/null 2>&1 || { log "not promoting: no valid signature for $f"; exit 1; }
    name="$(pacman -Qp "$s" 2>/dev/null | awk '{print $1}')"
    [[ "$held" == *" $name "* ]] || { log "not promoting: $f holds ${name:-no package}, which is not held in /etc/pacman.conf"; exit 1; }
    names+=("$name")
    files+=("$s")
  done
  save_prev "${names[@]}" || exit 1
  if [[ -n "$DRYRUN" ]]; then log "[dry-run] would install: ${files[*]}"; finish_promote; return; fi
  write_promote_conf "${names[@]}"
  if ! pacman --config "$PROMOTE_CONF" -U --noconfirm "${files[@]}"; then
    log "install failed. Check pacman -Q ${names[*]} against $STATE/promote-prev"; exit 1
  fi
  finish_promote
}

health() {
  [[ -f "$STATE/promote-pending" ]] || exit 0
  exec 9>/run/arch-autoupgrade.lock
  flock -w 3600 9 || { log "could not take the lock for the health check"; exit 1; }
  local expect waited=0 count reason=""
  expect="$(cat "$STATE/expect-monitors" 2>/dev/null || echo 1)"

  # Kernel side first. It needs no login, and a broken driver can leave the
  # login screen black, so this check must not wait for a login.
  [[ -n "$DRYRUN" ]] || sleep 60
  reason="$(driver_problem)"
  if [[ -z "$reason" && -s "$STATE/expect-kernel" && "$(uname -r)" != "$(cat "$STATE/expect-kernel")" ]]; then
    reason="booted kernel $(uname -r), expected $(cat "$STATE/expect-kernel")"
  fi

  if [[ -z "$reason" ]]; then
    until hypr_env >/dev/null || ((waited >= 1800)); do sleep 10; waited=$((waited + 10)); done
    if hypr_env >/dev/null; then
      [[ -n "$DRYRUN" ]] || sleep 20
      count="$(monitor_count)"
      reason="$(driver_problem)"
      if [[ -z "$reason" ]] && ((count < expect)); then
        reason="Hyprland shows $count monitors, expected $expect"
      fi
    else
      # No login can also mean no login screen, so read the logs again: an SDDM
      # failure after the first check would otherwise pass (review 2026-12-19).
      reason="$(driver_problem)"
      [[ -n "$reason" ]] || log "no login within 30 minutes, so the monitor count was not checked; log checks passed"
    fi
  fi

  if [[ -z "$DRYRUN" ]]; then
    systemctl disable arch-autoupgrade-health.service
    rm -f "${STATE:?}/promote-pending"
  fi
  if [[ -z "$reason" ]]; then
    [[ -n "$DRYRUN" ]] || rm -f "${STATE:?}/held-notified"
    notify normal "Promotion passed" "Held packages are on their new versions and stay held there."
    alert INFO "promotion passed, held packages now: $(ignored_pkgs | xargs pacman -Q 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
    return 0
  fi
  rollback "$reason"
}

# Prints why the driver looks broken in this boot, or nothing.
driver_problem() {
  if grep -q -E 'Flip event timeout|NVRM: Xid' < <(journalctl -b -k --no-pager); then
    echo "NVIDIA flip timeouts or Xid errors in the kernel log"
  elif grep -q '^nvidia' < <(ignored_pkgs) && [[ ! -e /proc/driver/nvidia/version ]]; then
    echo "the NVIDIA kernel module is not loaded"
  elif grep -q 'Could not start Display server' < <(journalctl -b -u sddm --no-pager 2>/dev/null); then
    echo "the login screen's X server did not start (SDDM), for example an X driver ABI mismatch"
  fi
}

rollback() {
  local reason="$1" prev=()
  mapfile -t prev <"$STATE/promote-prev"
  log "health check failed: $reason"
  log "rolling back to: $(printf '%s\n' "${prev[@]}" | xargs -n1 basename | tr '\n' ' ')"
  if [[ -n "$DRYRUN" ]]; then
    log "[dry-run] would record as known bad: $(ignored_pkgs | xargs pacman -Q 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
    log "[dry-run] would run: pacman -U --noconfirm ${prev[*]}"
    log "[dry-run] would alert, then reboot"
    alert WARN "promotion failed ($reason), rolled back to the previous kernel and driver, rebooting"
    return 0
  fi
  ignored_pkgs | xargs pacman -Q 2>/dev/null >>"$STATE/known-bad"
  if ! restore_prev; then
    # Keep the health check for the next boot and do not reboot onto the broken set
    # (review 2026-12-19).
    touch "$STATE/promote-pending"
    systemctl enable arch-autoupgrade-health.service
    echo "$(date '+%F %T') rollback FAILED: $reason" >>"$STATE/history"
    alert WARN "promotion failed ($reason) and the rollback failed too, not rebooting. journalctl -u arch-autoupgrade-health"
    return 1
  fi
  echo "$(date '+%F %T') rolled back: $reason" >>"$STATE/history"
  alert WARN "promotion failed ($reason), rolled back to the previous kernel and driver, rebooting"
  if [[ -n "$NOREBOOT" ]]; then
    log "reboot skipped (ARCH_AUTOUPGRADE_NOREBOOT)"
  else
    quit_firefox_for_reboot
    systemctl reboot
  fi
}

# --- Install, check -------------------------------------------------------------

install_units() {
  install -m 0755 "$(readlink -f "$0")" "$SELF_INSTALLED"
  mkdir -p "$STATE"
  # Restart sshd after every openssh upgrade, whoever runs pacman (see restart_stale_sshd).
  mkdir -p /etc/pacman.d/hooks
  cat >/etc/pacman.d/hooks/90-restart-sshd.hook <<'HOOK'
# Written by arch-autoupgrade --install (dotfiles linux/arch-autoupgrade.sh).
# A running sshd keeps its old binary after an openssh upgrade, and new logins
# can fail until it restarts (Arch news, 2024-07-01). Open sessions survive a restart.
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = openssh

[Action]
Description = Restarting sshd so new logins use the upgraded openssh...
When = PostTransaction
Exec = /bin/sh -c '/usr/bin/sshd -t && /usr/bin/systemctl try-restart sshd.service'
HOOK
  cat >"$UNIT_DIR/arch-autoupgrade.service" <<EOF
[Unit]
Description=Daily Arch upgrade (repo and AUR, held packages excluded)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Nice=10
TimeoutStartSec=2h
ExecStart=/usr/bin/systemd-inhibit --what=sleep:idle --who=arch-autoupgrade --why="Upgrading packages" $SELF_INSTALLED --run
EOF
  cat >"$UNIT_DIR/arch-autoupgrade.timer" <<EOF
[Unit]
Description=Daily Arch upgrade at 04:30 Eastern

[Timer]
OnCalendar=*-*-* 04:30:00 America/New_York
Persistent=true
WakeSystem=true

[Install]
WantedBy=timers.target
EOF
  cat >"$UNIT_DIR/arch-autoupgrade-health.service" <<EOF
[Unit]
Description=Health check after promoting held kernel and driver packages
After=multi-user.target graphical.target

[Service]
Type=simple
ExecStart=$SELF_INSTALLED --health

[Install]
WantedBy=multi-user.target
EOF
  # Start from today's state: news read so far is acknowledged, and held
  # versions already known are not announced again.
  install -d -m 0700 "$CONF_DIR"
  [[ -f "$STATE/news-ack" ]] || ack_news || true
  seed_aur_hosts
  [[ -f "$STATE/held-notified" ]] ||
    pacman -Qu 2>/dev/null | grep '\[ignored\]' | awk '{print $1, $4}' | sort >"$STATE/held-notified"
  systemctl daemon-reload
  systemctl enable --now arch-autoupgrade.timer
  systemctl list-timers arch-autoupgrade.timer --no-pager
}

uninstall_units() {
  systemctl disable --now arch-autoupgrade.timer 2>/dev/null
  systemctl disable arch-autoupgrade-health.service 2>/dev/null
  rm -f "${UNIT_DIR:?}"/arch-autoupgrade{.service,.timer,-health.service} "${SELF_INSTALLED:?}" \
    /etc/pacman.d/hooks/90-restart-sshd.hook
  systemctl daemon-reload
  log "removed; state kept in $STATE"
}

check() {
  systemctl list-timers arch-autoupgrade.timer --no-pager 2>/dev/null
  if [[ -f "$STATE/last-good" ]]; then
    log "last good run: $(date -d "@$(cat "$STATE/last-good")" '+%F %H:%M %Z')"
  else
    log "no good run yet"
  fi
  log "held in pacman.conf: $(ignored_pkgs | tr '\n' ' ')"
  if [[ -r "$TOPIC_FILE" ]]; then log "ntfy alerts: on"; else log "ntfy alerts: OFF, no $TOPIC_FILE"; fi
  log "AUR apps with recorded download sites: $(find "$AUR_HOSTS" -type f ! -name '*.alerted' 2>/dev/null | wc -l)"
  log "repo updates waiting: $(checkupdates 2>/dev/null | wc -l)"
  log "AUR updates waiting: $(runuser -u "$DESK_USER" -- yay -Qua 2>/dev/null | wc -l)"
  local unread
  if ! unread="$(unread_news)"; then log "Arch news: feed unreachable"
  elif [[ -z "$unread" ]]; then log "Arch news: nothing unread"
  else log "Arch news unread (run --ack-news after reading): $(tr '\n' ';' <<<"$unread")"; fi
  if [[ -f "$STATE/history" ]]; then tail -3 "$STATE/history"; fi
}

case "${1:-}" in
  --run | --now) need_root "$@"; run ;;
  --check) need_root "$@"; check ;;
  --ack-news) need_root "$@"; mkdir -p "$STATE"; ack_news && run ;;
  --promote) need_root "$@"; promote ;;
  --promote-to) need_root "$@"; shift; promote_to "$@" ;;
  --health) need_root "$@"; health ;;
  --approve-aur) need_root "$@"; approve_aur "${2:-}" ;;
  --install) need_root "$@"; install_units ;;
  --uninstall) need_root "$@"; uninstall_units ;;
  *) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
esac
