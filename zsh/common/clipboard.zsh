# Clipboard functions

# Detect clipboard command
if [[ "$OSTYPE" == "darwin"* ]]; then
  _clip_copy() { pbcopy; }
  _clip_paste() { pbpaste; }
elif [[ -n "$WAYLAND_DISPLAY" ]]; then
  _clip_copy() { wl-copy; }
  _clip_paste() { wl-paste; }
elif [[ -n "$DISPLAY" ]]; then
  _clip_copy() { xclip -selection clipboard; }
  _clip_paste() { xclip -selection clipboard -o; }
else
  # Headless, for example ssh with neither DISPLAY nor WAYLAND_DISPLAY. Fail,
  # so the callers below report that nothing was copied instead of announcing
  # a copy that never happened.
  _clip_copy() { print -u2 "No clipboard available"; return 1; }
  _clip_paste() { print -u2 "No clipboard available"; return 1; }
fi

# Ctrl+O copies current command line
copybuffer() {
  if printf '%s' "$BUFFER" | _clip_copy; then
    zle -M "Copied to clipboard"
  else
    zle -M "Not copied: no clipboard"
    return 1
  fi
}
zle -N copybuffer
bindkey '^O' copybuffer

# Copy file contents
copyfile() {
  [[ -z "$1" ]] && { echo "Usage: copyfile <file>"; return 1; }
  # Not `A && B || C`: a failed copy used to fall into the "not found" branch.
  if [[ ! -f "$1" ]]; then
    echo "File not found: $1"
    return 1
  fi
  if _clip_copy < "$1"; then
    echo "Copied: $1"
  else
    echo "Not copied: $1"
    return 1
  fi
}

# Copy path
copypath() {
  # Not `local path`: zsh ties `path` to PATH, so shadowing it replaced PATH
  # with the argument and every command below failed to be found.
  local target="${1:-.}" resolved
  if [[ ! -e "$target" ]]; then
    echo "Not found: $target"
    return 1
  fi
  if ! resolved="$(realpath "$target")"; then
    echo "Could not resolve: $target"
    return 1
  fi
  if printf '%s' "$resolved" | _clip_copy; then
    echo "Copied: $resolved"
  else
    echo "Not copied: $resolved"
    return 1
  fi
}
