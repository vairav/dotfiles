---
title: Shell
nav_order: 5
---

# Shell

## Startup files and PATH on the Macs

zsh reads `~/.zshenv` in every shell, then `/etc/zprofile` and `~/.zprofile` in
login shells, then `~/.zshrc` in interactive shells. `~/.zshenv` (from the vault)
puts mise's shims first on PATH, so scripts and non-interactive shells find
mise's python3 and node. On macOS, `/etc/zprofile` then runs `path_helper`,
which moves the system folders back to the front, so `tag-macos/zprofile` ends
by putting the shims first again. Installers (Homebrew, MacPorts, Kiro, Codex,
the Hermes Agent) append to `~/.zprofile`; since it is a link into this repo,
their edits show in `git status`. Keep the lines worth keeping and move them
above the mise block at the end. Interactive shells run `mise activate`, which
puts the real install folders ahead of the shims. A plain `zsh -c` reads only
`~/.zshenv`, so it has the shims but not `~/.local/bin` (where the native
`claude` and `codex` live), and `zsh -f` reads no user file at all. The Linux
desks get no `~/.zprofile` from the dotfiles.

## Install packages

### Oh My Posh

```shell
yay -S oh-my-posh
```

Reference video: https://www.youtube.com/watch?v=9U8LCjuQzdc
