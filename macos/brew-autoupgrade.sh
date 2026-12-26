#!/usr/bin/env bash
#
# Homebrew auto-upgrade agent: keep formulae and casks current without touching
# working hours. launchd starts this every evening at 18:35 (the dinner window,
# when the Mac plays a show); it upgrades only when the last good run is 3 or
# more days old, so a missed or failed evening is retried the next evening.
#
# Per evening tick:
#   last good run under 3 days ago -> nothing but the start and end lines in the log
#   fired outside 18:30-19:15      -> no upgrade (the Mac slept through 18:35 and
#                                     launchd fired on wake); notify and leave it
#                                     to the next evening
#   otherwise                      -> brew update, upgrade formulae and casks,
#                                     cleanup, one notification
#
# Never disturbs: a cask whose app is open is skipped (brew would quit it), tmux
# is skipped while a tmux server runs (a new client against an old server can
# refuse to talk to it), and nothing waits on a password (launchd has no terminal,
# so a cask that needs sudo fails fast and is listed as needing you). Casks that
# update themselves are upgraded too, when Homebrew sees the installed app as older
# than the cask (it reads the version inside an app bundle; a package-installer cask
# such as Zoom goes by Homebrew's own record).
# Pinned formulae and casks are left alone by brew itself and left out here.
# omp (can1357/tap/omp) is trusted by formula name before `brew outdated` so Homebrew
# can load it, and only on a Mac where omp is installed. The whole
# tap is never trusted; a failed trust is logged and does not stop the run.
#
# A failed run (brew update failed, so nothing was upgraded) shows a dialog that
# stays until dismissed and does not count as a good run, so the next evening
# retries. A single tool or app that fails (a link conflict, a password) does not
# stop the rest; it is named under "Needs you" in a dialog, because a retry would
# hit the same problem. `--now` runs it by hand at any time and counts as a good run.
#
# Log: every start writes a "start:" line at once and every end writes an "end:" line with
# the reason and the exit code, a skipped evening included. A "start:" line with no "end:"
# line after it means the run is still going or was killed outright.
#
# On screen: every run posts a notification when it starts (what it is about to
# upgrade) and when it ends. Run from a terminal, it also shows each step and
# brew's own output and progress bars live, and a cask that needs your password
# asks for it there instead of being skipped.
#
# Usage:
#   brew-autoupgrade.sh              # launchd entry point
#   brew-autoupgrade.sh --now        # run now, ignoring the interval and window
#   brew-autoupgrade.sh --check      # print what the next tick would do
#   brew-autoupgrade.sh --install    # write and load the LaunchAgent
#   brew-autoupgrade.sh --uninstall  # unload and remove the LaunchAgent
#   BAU_NOW="YYYY-MM-DD HH:MM" brew-autoupgrade.sh --check   # test hook: fake clock
#
set -euo pipefail

# Homebrew lives in /opt/homebrew on Apple Silicon and in /usr/local on Intel (the
# same probe as install.sh).
BREW_PREFIX=/opt/homebrew
for _p in "${HOMEBREW_PREFIX:-}" /opt/homebrew /usr/local; do
  if [[ -n "$_p" && -x "$_p/bin/brew" ]]; then BREW_PREFIX=$_p; break; fi
done
unset _p
export PATH="$BREW_PREFIX/bin:$BREW_PREFIX/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_INSTALL_CLEANUP=1
# Self-updating (`auto_updates`) apps are upgraded here too, next to their own updaters.
# For an app bundle, Homebrew 7 upgrades only when the app's own
# version is older than the cask, so an app that already updated itself is left alone.
# Do not set HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS.

LABEL="local.vairav.brew-autoupgrade"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
HOUR=18 MINUTE=35        # launchd start time (local time, America/New_York)
WINDOW_END=1915          # a tick that fires later than this does not upgrade
INTERVAL_HOURS=70        # 3 days, less slack so a few minutes of drift never costs a day
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/brew-autoupgrade"
LAST_GOOD="$STATE_DIR/last-good"
LOG="$HOME/Library/Logs/brew-autoupgrade.log"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG"; }

# The start line comes before anything that can fail, and the traps make sure that every
# way out leaves a reason. REASON keeps its first value when a command fails under set -e.
REASON="stopped on an error"
finish() {
  local rc=$?
  log "end: $REASON (exit $rc)"
}
mkdir -p "$(dirname "$LOG")"
log "start: ${1:-scheduled} (pid $$)"
trap finish EXIT
trap 'REASON="stopped by SIGHUP"; exit 129' HUP
trap 'REASON="stopped by SIGINT"; exit 130' INT
trap 'REASON="stopped by SIGTERM"; exit 143' TERM

if [[ -n "${BAU_NOW:-}" ]]; then
  NOW=$(date -j -f "%Y-%m-%d %H:%M" "$BAU_NOW" +%s)
else
  NOW=$(date +%s)
fi
HHMM=$(date -r "$NOW" +%H%M)

# True when a person started this from a terminal (launchd gives no terminal).
interactive() { [[ -t 1 ]]; }

# A step line: logged, and printed in bold when run from a terminal.
step() {
  log "$*"
  if interactive; then printf '\033[1m==> %s\033[0m\n' "$*"; fi
}

# Runs a brew command with its output in the log. From a terminal it runs under
# script(1), which keeps brew's terminal output (progress bars included) on screen
# while appending the same output to the log.
run() {
  if interactive; then
    script -q -a "$LOG" "$@"
  else
    "$@" </dev/null >>"$LOG" 2>&1
  fi
}

notify() {
  osascript -e "display notification \"$1\" with title \"Homebrew\"" >/dev/null 2>&1 || true
}

# A dialog stays on screen until dismissed, so a failure is not lost in
# Notification Center. Backgrounded so the script does not wait on the click.
alert() {
  notify "$1"
  osascript -e "display dialog \"$1\" with title \"Homebrew\" buttons {\"OK\"} default button 1 with icon caution" \
    >/dev/null 2>&1 &
}

hours_since_good() {
  [[ -f "$LAST_GOOD" ]] || { echo 9999; return; }
  echo $(( (NOW - $(cat "$LAST_GOOD")) / 3600 ))
}

# Prints the decision for this tick: skip-recent, missed-window or run.
decide() {
  if (( $(hours_since_good) < INTERVAL_HOURS )); then
    echo skip-recent
  elif (( 10#$HHMM < 10#$(printf '%02d%02d' "$HOUR" "$MINUTE") - 5 || 10#$HHMM > 10#$WINDOW_END )); then
    echo missed-window
  else
    echo run
  fi
}

# True when the app of a cask is running, judged by its executable path.
cask_app_running() {
  local app
  while IFS= read -r app; do
    [[ -n "$app" ]] && pgrep -qf "/Applications/$app/Contents/MacOS/" && return 0
  done < <(brew info --cask --json=v2 "$1" 2>/dev/null | python3 -c '
import json, sys
for c in json.load(sys.stdin)["casks"]:
    for a in c["artifacts"]:
        for item in a.get("app", []):
            if isinstance(item, str):
                print(item)')
  return 1
}

# Puts what brew said about a failed cleanup on one line: the Error lines with the indented
# paths under them, and the last "Permission denied" warning. $1 is the size of the log
# before the cleanup started, empty when it is not known. Never fails, at most 400 characters.
cleanup_error() {
  [[ -n "$1" ]] || { echo "the log could not be read"; return 0; }
  tail -c +"$(($1 + 1))" "$LOG" | LC_ALL=C sed $'s/\x1b\\[[0-9;]*m//g; s/\r//g' | LC_ALL=C awk '
    /Error:/ { sub(/.*Error:/, "Error:"); err = err (err ? " " : "") $0; more = 1; next }
    more && /^  / { sub(/^ +/, ""); err = err " " $0; next }
    { more = 0 }
    /Warning: Permission denied/ { sub(/.*Warning:/, "Warning:"); warn = $0 }
    END {
      out = err (err && warn ? "; " : "") warn
      if (length(out) > 400) out = substr(out, 1, 400) " ..."
      print out ? out : "no Error line found in the log"
    }' || echo "the log could not be read"
}

# Trusts only can1357/tap/omp, and only where omp is installed. Homebrew 6+ refuses to
# load an untrusted formula, and an untrusted installed formula makes `brew outdated`
# fail for every formula. Trust lives in trust.json by formula name and survives
# version upgrades. Never trusts the tap or any other formula; a failure is logged
# and never stops the rest of the job.
trust_omp() {
  local formula="can1357/tap/omp"
  if ! brew list --formula "$formula" >/dev/null 2>&1; then
    log "Skipping trust of $formula: omp is not installed on this Mac"
    return 0
  fi
  step "Trusting formula $formula"
  if run brew trust --formula "$formula"; then
    log "Trust step done: $formula"
  else
    log "WARNING: could not trust $formula; continuing with the rest of the job"
  fi
  return 0
}

upgrade() {
  mkdir -p "$STATE_DIR"
  step "Updating the Homebrew package lists"
  if ! run brew update; then
    log "brew update failed"
    REASON="brew update failed, nothing upgraded"
    alert "Upgrade did not run: brew update failed. Run brew-autoupgrade.sh --now, or it retries tomorrow at 18:35. Log: $LOG"
    return 1
  fi

  trust_omp

  # Pinned packages are still outdated to brew, and `brew upgrade` of a pinned one fails,
  # so a pin would land in "Needs you" on every run. The JSON's pinned field leaves them
  # out, and it names each package exactly as `brew upgrade` takes it.
  # Read both lists first: inside a process substitution a failed brew or jq would look
  # like "everything current" and the run would count as good.
  local outdated_formulae outdated_casks
  if ! outdated_formulae=$(brew outdated --formula --json=v2 | jq -r '.formulae[] | select(.pinned | not) | .name') ||
     ! outdated_casks=$(brew outdated --cask --json=v2 | jq -r '.casks[] | select(.pinned | not) | .name'); then
    log "brew outdated failed"
    REASON="brew outdated failed, nothing upgraded"
    alert "Upgrade did not run: brew outdated failed. Run brew-autoupgrade.sh --now, or it retries tomorrow at 18:35. Log: $LOG"
    return 1
  fi
  local formulae=() held=() needs_you=() done_count=0 f c
  while IFS= read -r f; do
    [[ -z "$f" ]] && continue
    if [[ "${f##*/}" == tmux ]] && pgrep -qx tmux; then held+=("tmux"); continue; fi
    formulae+=("$f")
  done <<<"$outdated_formulae"
  local casks=()
  while IFS= read -r c; do [[ -n "$c" ]] && casks+=("$c"); done <<<"$outdated_casks"

  local start_msg="Upgrading ${#formulae[@]} tools and checking ${#casks[@]} apps. This can take 10 minutes."
  (( ${#formulae[@]} + ${#casks[@]} )) || start_msg="Everything is current. Cleaning up."
  step "$start_msg"
  notify "$start_msg"

  if (( ${#formulae[@]} )); then
    step "Upgrading tools: ${formulae[*]}"
    local log_offset failed=()
    log_offset=$(stat -f %z "$LOG")
    # brew also upgrades outdated dependents of what it upgrades, which would pull in a
    # held tmux (libevent is a dependency of it), so that check is off while tmux is held.
    local no_dependents=()
    [[ " ${held[*]:-} " == *" tmux "* ]] && no_dependents=(env HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1)
    if run ${no_dependents[@]+"${no_dependents[@]}"} brew upgrade --formula "${formulae[@]}"; then
      done_count=${#formulae[@]}
    else
      # brew keeps going past a broken formula (a link conflict, say) and fails
      # at the end. Name the ones that hit an Error and carry on with the apps;
      # a retry tomorrow would hit the same conflict, so they go to "Needs you".
      while IFS= read -r f; do failed+=("$f"); done < <(
        tail -c +"$((log_offset + 1))" "$LOG" | sed $'s/\x1b\\[[0-9;]*m//g; s/\r//g' |
          awk '/^==> Upgrading [^ ]+ *$/ {name = $3} /^Error:/ && name {print name; name = ""}' | sort -u)
      (( ${#failed[@]} )) || failed=("some tools")
      done_count=$(( ${#formulae[@]} - ${#failed[@]} ))
      (( done_count >= 0 )) || done_count=0
      step "Tools that failed: ${failed[*]}"
      needs_you+=("${failed[@]}")
    fi
  fi

  for c in ${casks[@]+"${casks[@]}"}; do
    if cask_app_running "$c"; then step "Skipping $c: its app is open"; held+=("$c"); continue; fi
    step "Upgrading app: $c"
    if run brew upgrade --cask "$c"; then
      done_count=$((done_count + 1))
    else
      needs_you+=("$c")
    fi
  done

  # Every tool mise owns globally (config/mise/conf.d/*.toml, tag-macos python-tools.toml),
  # each inside its own pin: node stays on its major, the uv-built Python tools keep their
  # uvx_args. Until 2026-12-20 this upgraded only the coding-agent CLIs, so Node and the
  # Python tools never moved here although their files said they did. --cd "$HOME" keeps a
  # project's local mise.toml out of it. `mise exec` puts the global Node on PATH, which the
  # npm backend needs.
  if command -v mise >/dev/null; then
    step "Upgrading mise tools"
    # MISE_EXEC_AUTO_INSTALL=false: `mise exec` must not install missing global tools
    # in the middle of an upgrade.
    run env MISE_EXEC_AUTO_INSTALL=false mise --cd "$HOME" exec -- mise --cd "$HOME" upgrade \
      || needs_you+=("mise tools (mise upgrade)")
  fi

  step "Removing old versions"
  local cleanup_offset cleanup_rc=0
  cleanup_offset=$(stat -f %z "$LOG") || cleanup_offset=""  # only for the log line below
  run brew cleanup --prune=30 || cleanup_rc=$?
  (( cleanup_rc == 0 )) ||
    log "cleanup failed (not fatal, exit $cleanup_rc): $(cleanup_error "$cleanup_offset")"
  echo "$NOW" >"$LAST_GOOD"

  # Smoke test after upgrades and cleanup: every mise-owned tool still starts,
  # and no Homebrew script points at an interpreter that is gone. A Python app
  # that broke because an interpreter was removed is reported in the evening
  # alert.
  step "Checking that the tools still start"
  local broken=() c f first interp ver
  for c in python3 node go uv deno bean-check bean-query fava ansible-playbook ansible-lint yamllint aws git-filter-repo rich nvr pre-commit ranger http pipenv yt-dlp speedtest-cli oci; do
    PATH="$HOME/.local/share/mise/shims:$PATH" command -v "$c" >/dev/null || continue
    # go has no --version flag; it prints its version with `go version`. launchd sets no
    # TERM, and ranger dies in curses setup without one, so the probe passes TERM=dumb.
    ver=--version; [[ $c == go ]] && ver=version
    PATH="$HOME/.local/share/mise/shims:$PATH" TERM="${TERM:-dumb}" "$c" "$ver" </dev/null >/dev/null 2>&1 || broken+=("$c")
  done
  # A tool the global mise config asks for but mise could not install (a failed
  # upgrade rebuild, say) has no shim, so the loop above skips it: name it here.
  # No ai-clis exception: the coding-agent CLIs moved to tag-personal in the vault,
  # so a work machine has no ai-clis file and this list is right on every machine.
  if command -v mise >/dev/null; then
    local missing
    missing=$(mise --cd "$HOME" ls --global --missing --no-header 2>/dev/null |
      awk '{printf "%s ", $1}')
    [[ -n $missing ]] && broken+=("not installed by mise: ${missing% }")
  fi
  # A dead ai-clis.toml link (public pulled, vault not yet linked) leaves the
  # seven coding-agent CLIs installed but unmanaged. Say so once with an alert
  # instead of leaving their shims silently broken.
  if [[ -L "$HOME/.config/mise/conf.d/ai-clis.toml" && ! -e "$HOME/.config/mise/conf.d/ai-clis.toml" ]]; then
    broken+=("coding-agent CLIs (dead ai-clis.toml link, run the dotfiles installer)")
  fi
  for f in "$BREW_PREFIX"/bin/*; do
    [[ -f $f ]] || continue
    IFS= read -r first <"$f" 2>/dev/null || continue
    [[ $first == '#!'* ]] || continue
    interp=${first#\#!}; interp=${interp# }; interp=${interp%% *}
    [[ -n $interp && ! -e $interp ]] && broken+=("$(basename "$f") (no $interp)")
  done
  (( ${#broken[@]} )) && needs_you+=("tools that no longer start: ${broken[*]}")

  local msg="$done_count upgraded"
  (( ${#held[@]} )) && msg+=", skipped while open: ${held[*]}"
  if (( ${#needs_you[@]} )); then
    msg+=". Needs you: ${needs_you[*]} (details in $LOG)"
    step "Done: $msg"
    alert "$msg"
  else
    step "Done: $msg"
    notify "$msg"
  fi
}

install_agent() {
  mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
  cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$SELF</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key>
    <integer>$HOUR</integer>
    <key>Minute</key>
    <integer>$MINUTE</integer>
  </dict>
  <!-- Without this, launchd closes the failure dialog the moment the script ends. -->
  <key>AbandonProcessGroup</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$LOG</string>
  <key>StandardErrorPath</key>
  <string>$LOG</string>
</dict>
</plist>
EOF
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  echo "loaded $LABEL: daily at $(printf '%02d:%02d' "$HOUR" "$MINUTE"), upgrades every 3 days"
}

case "${1:-}" in
  --now)       upgrade; REASON="upgrade finished" ;;
  --check)     echo "$(decide) (last good run $(hours_since_good)h ago, time $HHMM)"
               REASON="check only" ;;
  --install)   install_agent; REASON="installed the LaunchAgent" ;;
  --uninstall) launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true; rm -f "$PLIST"
               REASON="removed the LaunchAgent" ;;
  "")
    decision=$(decide)
    case "$decision" in
      skip-recent)
        REASON="skipped, last good run $(hours_since_good)h ago and the interval is ${INTERVAL_HOURS}h" ;;
      missed-window)
        log "fired at $HHMM, outside the evening window"
        alert "Upgrade skipped: the Mac was asleep at 18:35. Run brew-autoupgrade.sh --now, or it retries tomorrow at 18:35."
        REASON="skipped, fired at $HHMM outside the evening window" ;;
      run) upgrade; REASON="upgrade finished" ;;
      *) REASON="no decision from decide"; exit 1 ;;
    esac ;;
  *) echo "usage: $(basename "$0") [--now|--check|--install|--uninstall]" >&2
     REASON="unknown argument"; exit 2 ;;
esac
