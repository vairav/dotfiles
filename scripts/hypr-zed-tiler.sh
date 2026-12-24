#!/usr/bin/env bash
# Hyprland IPC watcher that tiles Zed windows when they open
# Uses socat to listen to Hyprland's event socket for instant response
#
# Zed opens as floating by default and ignores windowrule tile directives.
# This script listens for window open events and tiles Zed windows immediately.

set -euo pipefail

SOCKET_PATH="$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock"

if [[ ! -S "$SOCKET_PATH" ]]; then
    echo "Error: Hyprland socket not found at $SOCKET_PATH" >&2
    exit 1
fi

if ! command -v socat &>/dev/null; then
    echo "Error: socat is required but not installed" >&2
    exit 1
fi

echo "Listening for Zed windows on Hyprland socket..."

ZED_CLASS=dev.zed.Zed

socat -U - "UNIX-CONNECT:$SOCKET_PATH" | while IFS= read -r event; do
    # Event format: openwindow>>ADDRESS,WORKSPACE,CLASS,TITLE. The title is the
    # last field and may itself contain commas, so only the three fields before
    # it are split off, and the rest is left as the title.
    [[ "$event" == openwindow\>\>* ]] || continue
    payload=${event#openwindow>>}
    window_addr=${payload%%,*}
    rest=${payload#*,}
    rest=${rest#*,}
    window_class=${rest%%,*}

    # Compare the class field, never the whole event: matching the event made
    # any window whose TITLE happened to contain the class a target, so a
    # terminal editing this very script got toggled out of its tiling.
    [[ "$window_class" == "$ZED_CLASS" ]] || continue

    # Small delay to ensure window is fully initialized
    sleep 0.1

    # Toggle floating to tile the window
    hyprctl dispatch togglefloating "address:0x$window_addr" >/dev/null 2>&1 || \
    hyprctl dispatch togglefloating "class:$ZED_CLASS" >/dev/null 2>&1

    echo "Tiled Zed window: $window_addr"
done
