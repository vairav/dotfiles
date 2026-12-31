#!/usr/bin/env bash
#
# tmux-host: macOS starts the tmux server at login, and no terminal app owns it.
# Why: on 2026-12-30 a force quit of Alacritty ended the tmux server and every session in it.
#
# Usage:
#   tmux-host.sh --install      # build, sign, write and load the LaunchAgent
#   tmux-host.sh --uninstall    # unload and remove it (this ends a server that it owns)
#   tmux-host.sh --status       # who owns the running server
#   tmux-host.sh --build DIR    # only build "Tmux Host.app" into DIR (for tests)
#
# --install never touches a running server: the host waits beside it and takes over when it ends.
set -euo pipefail

LABEL="local.vairav.tmux-host"
SRC="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/Applications/Tmux Host.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/tmux-host.log"
DOMAIN="gui/$(id -u)"
TMUX_BIN=/opt/homebrew/bin/tmux
[[ -x $TMUX_BIN ]] || TMUX_BIN=/usr/local/bin/tmux

build() {
  local app="$1/Tmux Host.app" identity why="A program that runs inside tmux wants to use this."
  mkdir -p "$app/Contents/MacOS"
  xcrun clang -Os -Wall -Wextra -Werror -mmacosx-version-min=14.0 -o "$app/Contents/MacOS/tmux-host" "$SRC/tmux-host.c"
  local info="$app/Contents/Info.plist" key
  rm -f "$info"
  plutil -create xml1 "$info"
  plutil -insert CFBundleIdentifier -string "$LABEL" "$info"
  plutil -insert CFBundleName -string "Tmux Host" "$info"
  plutil -insert CFBundleExecutable -string tmux-host "$info"
  plutil -insert CFBundlePackageType -string APPL "$info"
  plutil -insert CFBundleShortVersionString -string 1.0 "$info"
  plutil -insert LSBackgroundOnly -bool true "$info"
  # Without a text here macOS refuses the request of a program inside tmux instead of asking.
  for key in NSLocalNetwork NSAppleEvents NSDesktopFolder NSDocumentsFolder NSDownloadsFolder \
    NSRemovableVolumes NSNetworkVolumes NSMicrophone NSCamera NSContacts NSCalendars \
    NSCalendarsFullAccess NSReminders NSRemindersFullAccess NSPhotoLibrary NSBluetoothAlways \
    NSLocation NSSpeechRecognition NSSystemAdministration; do
    plutil -insert "${key}UsageDescription" -string "$why" "$info"
  done
  # A real identity keeps the permissions over a rebuild. An ad hoc signature would lose them.
  identity=$(security find-identity -v -p codesigning | awk '/"Apple Development:/{print $2; exit}')
  [[ -n $identity ]] || echo "tmux-host: no Apple Development identity, signing ad hoc: macOS asks for the permissions again after each build" >&2
  codesign --force --sign "${identity:--}" --identifier "$LABEL" "$app"
  codesign --verify --strict "$app"
}

write_plist() {  # FILE LABEL LOG PROGRAM ARGS...
  local file=$1 label=$2 log=$3 arg; shift 3
  rm -f "$file"
  plutil -create xml1 "$file"
  plutil -insert Label -string "$label" "$file"
  plutil -insert ProgramArguments -array "$file"
  for arg in "$@"; do plutil -insert ProgramArguments -string "$arg" -append "$file"; done
  plutil -insert RunAtLoad -bool true "$file"
  plutil -insert KeepAlive -bool true "$file"
  plutil -insert AbandonProcessGroup -bool true "$file"
  plutil -insert ExitTimeOut -integer 15 "$file"
  plutil -insert ProcessType -string Interactive "$file"
  plutil -insert LimitLoadToSessionType -string Aqua "$file"
  # Apple TN3179: tells macOS which app answers for the local network permission of this job.
  plutil -insert AssociatedBundleIdentifiers -string "$LABEL" "$file"
  plutil -insert WorkingDirectory -string "$HOME" "$file"
  plutil -insert StandardOutPath -string "$log" "$file"
  plutil -insert StandardErrorPath -string "$log" "$file"
  # Only what tmux and its plugins need. Each pane is a login shell and sets up the rest itself,
  # so no access key gets into the environment of the server.
  plutil -insert EnvironmentVariables -dictionary "$file"
  plutil -insert EnvironmentVariables.PATH -string "$HOME/.local/bin:$(dirname "$TMUX_BIN"):/usr/bin:/bin:/usr/sbin:/sbin" "$file"
  plutil -insert EnvironmentVariables.LANG -string en_US.UTF-8 "$file"
  plutil -insert EnvironmentVariables.LC_ALL -string en_US.UTF-8 "$file"
  plutil -insert EnvironmentVariables.SHELL -string /bin/zsh "$file"
  # Alacritty and kitty used to hand this in. Programs read it for 24-bit colors.
  plutil -insert EnvironmentVariables.COLORTERM -string truecolor "$file"
}

case ${1:-} in
  --build)
    build "${2:?folder}"
    ;;
  --plist)  # for tests: FILE LABEL LOG PROGRAM ARGS...
    shift; write_plist "$@"
    ;;
  --install)
    mkdir -p "$HOME/Applications" "$(dirname "$PLIST")" "$(dirname "$LOG")"
    if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
      echo "tmux-host: already loaded. A new load ends the server it owns, so run --uninstall first." >&2
      exit 1
    fi
    build "$HOME/Applications"
    write_plist "$PLIST" "$LABEL" "$LOG" "$APP/Contents/MacOS/tmux-host" "$TMUX_BIN"
    launchctl bootstrap "$DOMAIN" "$PLIST"
    echo "loaded $LABEL, log $LOG"
    ;;
  --uninstall)
    launchctl bootout "$DOMAIN/$LABEL"
    rm -f "$PLIST"
    echo "removed $LABEL (the app stays in $APP, with its permissions)"
    ;;
  --status)
    server=$(tmux -N display-message -p '#{pid}') || { echo "no answer from a tmux server (reason above)"; exit 1; }
    parent=$(ps -o ppid= -p "$server" | tr -d ' ')
    if [[ $(ps -o command= -p "$parent") == *"/Tmux Host.app/"* ]]; then
      echo "good: server $server belongs to Tmux Host ($parent)"
    else
      echo "NOT protected: server $server was not started by Tmux Host"
      exit 1
    fi
    ;;
  --warn)  # called by tmux when a terminal attaches: say so when the server is not protected
    [[ -f $PLIST ]] || exit 0
    "$0" --status >/dev/null 2>&1 || tmux display-message -d 10000 "tmux is NOT protected: a terminal app owns this server (tmux-host.sh --status)"
    ;;
  *)
    sed -n '3,14p' "$0" | sed 's/^# \{0,1\}//'
    exit 64
    ;;
esac
