# Aliases

# Editor
alias vi="nvim"
alias vim="nvim"
alias v='$EDITOR'
alias nvchad="NVIM_APPNAME=nvim/nvchad nvim"

# Common
alias c='clear'

# Modern replacements
command -v bat &>/dev/null && alias cat='bat'

# eza replaces ls here, but eza with no path reads its standard input to the end.
# A shell whose stdin is an open socket (an agent's background shell) therefore
# hangs on `ls`, and with /dev/null as input eza lists nothing and says nothing.
# Decide at call time: eza only when input AND output are a terminal, else the
# plain ls, so agents and scripts keep the normal ls flags (-t, -T, -S mean other
# things in eza and end with an error there). `command` always runs the real ls.
#
# `--icons=auto`, NOT a bare `--icons`. In current eza the flag takes an
# OPTIONAL value (always|auto|never), so a bare `--icons` immediately followed
# by a path swallows the path as its value and eza exits 2:
#     ls ~/.tmux/plugins  ->  error: invalid value '/Users/...' for '--icons'
# Bare `ls` worked, and so did `ls -la <path>` (the flag stops at the next
# `-`). Attaching the value with `=` removes that ambiguity entirely.
# zim's utility module defines ls/ll as colour aliases; an alias and a function of
# the same name break each other in zsh, so drop them before defining the functions.
unalias ls ll la lt 2>/dev/null || true
ls() { if [[ -t 0 && -t 1 ]]; then eza --icons=auto "$@";                      else command ls "$@";    fi }
ll() { if [[ -t 0 && -t 1 ]]; then eza -al --icons=auto "$@";                  else command ls -al "$@"; fi }
la() { if [[ -t 0 && -t 1 ]]; then eza -a --icons=auto "$@";                   else command ls -a "$@"; fi }
lt() { if [[ -t 0 && -t 1 ]]; then eza -a --tree --level=1 --icons=auto "$@";  else command ls -a "$@"; fi }
# An alias completed as eza did, a function needs to be told.
(( ${+functions[compdef]} )) && compdef ls=eza ll=eza la=eza lt=eza 2>/dev/null

# Power commands
if [[ "$OSTYPE" == "darwin"* ]]; then
  alias shutdown='sudo shutdown -h now'
  alias reboot='sudo reboot'
  alias logout='osascript -e "tell application \"System Events\" to log out"'
elif [[ "$OSTYPE" == "linux-gnu"* ]]; then
  alias shutdown='systemctl poweroff'
  alias reboot='systemctl reboot'
  alias wifi='nmtui'
  alias update-grub='sudo grub-mkconfig -o /boot/grub/grub.cfg'

  # Hyprland
  if [[ -n "$HYPRLAND_INSTANCE_SIGNATURE" ]]; then
    alias lock='hyprlock'
    alias logout='hyprctl dispatch exit'
  # i3
  elif [[ -n "$I3SOCK" ]]; then
    alias logout='i3-msg exit'
  fi
fi
