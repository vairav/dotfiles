#!/usr/bin/env bash
# sidebar-update.sh [--now|--check|--install|--uninstall]
#
# Keeps a local build of tmux-agent-sidebar (github.com/hiroppy/tmux-agent-sidebar, MIT) in step
# with upstream releases, with our 4-line patch that turns off its two GitHub calls (the release
# check against api.github.com and `gh pr view`).
#
# Each run: fetch release tags; if the newest tag is not the one installed, copy that tag into
# releases/<tag>, apply local-no-network.patch with `git apply --3way`, build with
# `cargo build --release --locked`, check the binary prints the tag's version, then switch the
# `current` link and ~/.local/bin/tmux-agent-sidebar to it. If the patch or the build fails, the
# old binary stays and one memroute open item is filed for that tag.
#
#   (no flag)   what launchd runs weekly (Sunday 10:15 local time)
#   --now       the same, by hand
#   --check     print installed and newest tags, change nothing
#   --install   write the LaunchAgent local.vairav.sidebar-update
#   --uninstall remove the LaunchAgent
#
# Paths: source clone and builds in ~/.local/share/tmux-agent-sidebar, log in
# ~/Library/Logs/sidebar-update.log. TPM never manages this plugin: its update key would pull the
# unpatched upstream.
set -euo pipefail
export PATH="/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

HERE=$(cd "$(dirname "$0")" && pwd)
PATCH=${SIDEBAR_PATCH:-$HERE/local-no-network.patch}
REPO_URL=https://github.com/hiroppy/tmux-agent-sidebar.git
ROOT=${SIDEBAR_ROOT:-$HOME/.local/share/tmux-agent-sidebar}
SRC=$ROOT/src
LABEL=local.vairav.sidebar-update
PLIST=$HOME/Library/LaunchAgents/$LABEL.plist
LOG=$HOME/Library/Logs/sidebar-update.log
BIN_LINK=${SIDEBAR_BIN_LINK:-$HOME/.local/bin/tmux-agent-sidebar}
LOCK=${SIDEBAR_LOCK:-$ROOT/update.lock}
HAVE_LOCK=0

say() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# One update at a time. Two runs that both read the previous installed tag race:
# the slower one reaches `rm -rf releases/<tag>` after the faster one promoted
# that tag, so it deletes the build `current` points at. mkdir is the lock here
# because macOS ships no flock.
take_lock() {
  mkdir -p "$(dirname "$LOCK")"
  if mkdir "$LOCK" 2>/dev/null; then HAVE_LOCK=1; return 0; fi
  # A killed run leaves the directory behind. An hour is far past any fetch,
  # patch and build, so a lock that old names no update that is still running.
  if [[ -n $(find "$LOCK" -maxdepth 0 -mmin +60 2>/dev/null) ]] && rmdir "$LOCK" 2>/dev/null; then
    say "broke a lock older than an hour"
    if mkdir "$LOCK" 2>/dev/null; then HAVE_LOCK=1; return 0; fi
  fi
  say "another update holds $LOCK, this run does nothing"
  return 1
}

release_lock() {
  [[ $HAVE_LOCK == 1 ]] || return 0
  HAVE_LOCK=0
  rmdir "$LOCK" 2>/dev/null || say "could not release $LOCK"
}

installed_tag() { [[ -L $ROOT/current ]] && basename "$(readlink "$ROOT/current")" || echo none; }

# Prints the newest release tag. Fails when the fetch fails: without that, the
# tag list of the local clone survives a failed fetch and a stale tag reads as
# the newest one, so the update reports "up to date" and checks as healthy.
newest_tag() {
  git -C "$SRC" fetch --quiet --tags --force origin || return 1
  git -C "$SRC" tag -l 'v[0-9]*' | sort -V | tail -1
}

file_failure() { # tag reason
  local marker=$ROOT/failed-$1
  [[ -e $marker ]] && return 0
  : >"$marker"
  if [[ -n ${SIDEBAR_NO_FILE:-} ]]; then say "would file an open item: $1: $2"; return 0; fi
  memroute add open-item --segment home --status open --stacks agent-comms --terminal sidebar-update \
    --title "tmux-agent-sidebar $1 not installed: $2 ($(date +%m-%d))" \
    "sidebar-update could not install upstream release $1 of tmux-agent-sidebar: $2. The previous build ($(installed_tag)) stays in use. Log: $LOG. Script: dotfiles tmux/agent-sidebar/sidebar-update.sh." \
    >/dev/null 2>&1 || say "memroute add failed; the failure is only in this log"
  memroute view write --segment home >/dev/null 2>&1 || true
}

update() {
  # Set here, not at the top: `--now` runs this in a pipeline subshell, which
  # resets traps caught by the parent. No `||` after update_locked, which would
  # turn off set -e for the whole function.
  trap release_lock EXIT
  trap 'release_lock; exit 130' INT TERM
  take_lock || return 1
  update_locked
  release_lock
}

update_locked() {
  mkdir -p "$ROOT/releases"
  [[ -d $SRC/.git ]] || git clone --quiet "$REPO_URL" "$SRC"
  local tag cur dir
  if ! tag=$(newest_tag); then say "could not fetch the release tags"; return 1; fi
  cur=$(installed_tag)
  [[ -n $tag ]] || { say "no release tags found"; return 1; }
  if [[ $tag == "$cur" ]]; then say "up to date at $tag"; return 0; fi
  say "installing $tag (was $cur)"
  dir=$ROOT/releases/$tag
  rm -rf "$dir"
  git -C "$SRC" worktree prune
  git -C "$SRC" worktree add --quiet --detach "$dir" "refs/tags/$tag"
  if ! git -C "$dir" apply --3way "$PATCH"; then
    say "patch does not apply to $tag"; git -C "$SRC" worktree remove --force "$dir"
    file_failure "$tag" "the local no-network patch does not apply"; return 1
  fi
  # The two GitHub calls must still be switched off after a 3-way merge.
  if ! grep -q 'Local build: no release check' "$dir/src/version.rs" || ! grep -q 'Local build: no gh pr view' "$dir/src/git.rs"; then
    say "patch applied but its markers are missing"; git -C "$SRC" worktree remove --force "$dir"
    file_failure "$tag" "the patched source lost its no-network markers"; return 1
  fi
  if ! (cd "$dir" && cargo build --release --locked --quiet); then
    say "build failed for $tag"; git -C "$SRC" worktree remove --force "$dir"
    file_failure "$tag" "cargo build --locked failed"; return 1
  fi
  local want got
  want=$(sed -n 's/^version *= *"\(.*\)"/\1/p' "$dir/Cargo.toml" | head -1)
  got=$("$dir/target/release/tmux-agent-sidebar" version 2>/dev/null || true)
  if [[ $got != *"$want"* ]]; then
    say "built binary reports '$got', expected $want"; file_failure "$tag" "the built binary reports the wrong version"; return 1
  fi
  ln -sfn "$dir" "$ROOT/current.new"
  mv -fh "$ROOT/current.new" "$ROOT/current"
  mkdir -p "$(dirname "$BIN_LINK")"
  ln -sfn "$ROOT/current/target/release/tmux-agent-sidebar" "$BIN_LINK"
  say "installed $tag"
  # Keep the newest three releases.
  local old
  for old in $(ls -1 "$ROOT/releases" | sort -V | awk -v n="$(ls -1 "$ROOT/releases" | wc -l)" 'NR <= n - 3'); do
    [[ $ROOT/releases/$old == "$(readlink "$ROOT/current")" ]] || git -C "$SRC" worktree remove --force "$ROOT/releases/$old" 2>/dev/null || true
  done
}

case ${1:-} in
  "") exec >>"$LOG" 2>&1; update ;;
  --now) update 2>&1 | tee -a "$LOG" ;;
  --check)
    [[ -d $SRC/.git ]] || { echo "not installed yet (no clone at $SRC)"; exit 0; }
    if ! newest=$(newest_tag); then
      echo "installed: $(installed_tag)   newest: unknown, the tag fetch failed" >&2
      exit 1
    fi
    echo "installed: $(installed_tag)   newest: $newest" ;;
  --install)
    mkdir -p "$(dirname "$PLIST")"
    cat >"$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$HERE/sidebar-update.sh</string></array>
  <key>StartCalendarInterval</key>
  <dict><key>Weekday</key><integer>0</integer><key>Hour</key><integer>10</integer><key>Minute</key><integer>15</integer></dict>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PL
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$PLIST"
    echo "installed $LABEL (Sunday 10:15). Trial now: launchctl kickstart gui/$(id -u)/$LABEL" ;;
  --uninstall)
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    rm -f "$PLIST"; echo "removed $LABEL" ;;
  *) sed -n 2,22p "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
