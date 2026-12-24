#!/usr/bin/env bash
#
# Install the tools that mise owns on every Mac: the Python command-line apps,
# uv, Deno and Python itself (tag-macos/config/mise/conf.d/python-tools.toml)
# and Go (tag-macos/config/mise/conf.d/go.toml). Their Brewfile lines are
# comments, so without this step a new Mac would have the config files but none
# of the tools until the evening upgrade job ran (2026-12-20).
#
# Runs after rcup, because mise reads each tool's options (uvx_args, extras) from
# the linked files. Called by install.sh and by the vault's setup.sh. The
# coding-agent CLIs live in tag-personal in the vault (not this repo), so a plain
# mise install is right on every machine and they need no case here.
#
# Idempotent: mise skips what is already installed.

set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'
info() { echo -e "${GREEN}[INFO]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }

[[ "$(uname -s)" == "Darwin" ]] || exit 0
if ! command -v mise >/dev/null 2>&1; then
    warn "mise not installed - skipping the Mac mise tools"
    exit 0
fi

tools=()
for file in "$HOME/.config/mise/conf.d/python-tools.toml" "$HOME/.config/mise/conf.d/go.toml"; do
    if [[ ! -f "$file" ]]; then
        warn "$file is not linked yet (run rcup first) - skipping it"
        continue
    fi
    # Tool names are the keys of [tools]: bare (python) or quoted ("pipx:fava").
    while IFS= read -r name; do
        [[ -n "$name" ]] && tools+=("$name")
    done < <(sed -n 's/^"\{0,1\}\([A-Za-z0-9:@/._-]*\)"\{0,1\} *=.*/\1/p' "$file")
done

# Length-guarded: /bin/bash on macOS is 3.2, where expanding an empty array
# under `set -u` is a fatal "unbound variable".
[[ ${#tools[@]} -gt 0 ]] || exit 0

info "Installing the Mac mise tools: ${tools[*]}"
# --cd "$HOME" keeps a project's own mise.toml out of it. No `mise exec` here: it
# would also install every other missing global tool, the coding-agent CLIs
# included, on a work machine. mise installs uv first, because the pipx: tools
# depend on it, and puts it on their PATH itself.
mise --cd "$HOME" install "${tools[@]}" \
    || warn "mise could not install every Mac tool; run: mise install"
