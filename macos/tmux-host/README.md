# tmux-host

macOS starts the tmux server at login, and no terminal app owns it.

On 2026-12-30 a Force Quit of Alacritty in Activity Monitor ended the tmux server with 12 Claude sessions and 8 other agents. macOS holds the app that started a program responsible for it, and Force Quit ends the whole group. A crash or `kill` of Alacritty does not do that. `Tmux Host.app` is a small signed program without a window. launchd (the macOS service manager) starts it at login, it runs `tmux -D` (the server in the foreground), and Alacritty, kitty and Terminal only attach.

| I want to | Type |
|---|---|
| see whether the running server is protected | `tmux-host.sh --status` |
| build, sign and load it | `tmux-host.sh --install` |
| remove it (ends the server it owns) | `tmux-host.sh --uninstall` |
| see the saved Claude sessions | `agents.py list` |
| reopen every Claude session in its old pane | `agents.py resume` |

- After an install, allow **Tmux Host** in System Settings, Privacy & Security: Local Network and Full Disk Access. Programs inside tmux use these permissions. The app is signed with the Apple Development identity, so they stay after a rebuild (tested) and should stay after a Homebrew upgrade of tmux. Full Disk Access has no popup: drag the app from `~/Applications` into the list.
- `--install` never touches a running server. The host waits beside it and takes over when it ends.
- `tmux kill-server` gives a fresh server after a second. tmux-continuum then restores the windows and folders.
- tmux 3.8 with `-D` reads its config only when the first client comes, and tmux-continuum restores only within ten seconds after the start. So the host sends a client at once.
- tmux-resurrect saves the layout every 15 minutes, and `agents.py save` notes the Claude sessions at the same time (`~/.local/state/tmux-agents`, the newest 40 maps). Reopen within an hour of the last request to reuse the prompt cache.
- A Homebrew upgrade of tmux needs a restart of the server to take effect. `brew-autoupgrade.sh` leaves tmux alone while a server runs.
- `agents.py resume` takes the last map from before the running server started, so it is right after a crash. `agents.py resume FILE` takes another one.
- Log: `~/Library/Logs/tmux-host.log`.
