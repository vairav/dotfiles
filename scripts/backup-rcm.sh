#!/usr/bin/env bash
# Run immediately before rcup -f with the same RCRC and HOME.
set -eu

if ! plan=$(lsrc) || [[ -z "$plan" ]]; then
  echo "Cannot read a nonempty rcm plan. Refusing to force links." >&2
  exit 1
fi

# Validate the whole plan before moving any files.
while IFS=: read -r dest src; do
  if [[ "$dest" != "$HOME/"?* || "$src" != /* || "$src" == *:* ||
        "$dest/" == */../* || "$dest/" == */./* || "$dest" == *//* || "$dest" == */ ]]; then
    echo "Invalid rcm destination or source for $dest" >&2
    exit 1
  fi
  if [[ ! -L "$dest" && "$dest" -ef "$src" ]]; then
    echo "Refusing to move the source itself at $dest" >&2
    exit 1
  fi
done <<< "$plan"

backup_dir=""
while IFS=: read -r dest src; do
  [[ -e "$dest" || -L "$dest" ]] || continue
  if [[ -L "$dest" && "$(readlink "$dest")" == "$src" ]]; then
    continue
  fi
  if [[ -z "$backup_dir" ]]; then
    mkdir -p "$HOME/.backup"
    backup_dir=$(mktemp -d "$HOME/.backup/dotfiles-$(date +'%d%b%Y-%I%M%p').XXXXXX")
    echo "Backing up existing files to $backup_dir"
  fi
  saved="$backup_dir${dest#"$HOME"}"
  mkdir -p "$(dirname "$saved")"
  mv "$dest" "$saved"
done <<< "$plan"
