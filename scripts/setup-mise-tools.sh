#!/usr/bin/env bash
#
# Install the global mise-managed IaC tools (terraform, tflint, and packer).
#
# These are tools Homebrew cannot provide any more or should not:
#   - HashiCorp's license change removed terraform and packer from
#     homebrew-core, and client work needs per-project versions of all three
#     rather than a single global copy.
#
# A repository with its own mise.toml overrides the global version
# automatically.
#
# On Arch Linux, pacman already installs terraform, tflint, and packer from
# packages/arch/devops.workstation.txt. Exiting early when pacman is present
# avoids writing an untracked ~/.config/mise/config.toml and duplicating them.
#
# On macOS, the tools are declared in
# tag-macos-workstation/config/mise/conf.d/iac-tools.toml, which rcm links into
# ~/.config/mise/conf.d/ on workstation Macs. This script reads the repository
# copy of that file (because packages/install.sh calls it before rcup runs) and
# installs each tool with `mise --cd "$HOME" install`. It never calls
# `mise use` on macOS, so ~/.config/mise/config.toml stays untouched.
#
# On non-Arch Linux, this script still calls `mise use --global` for each tool.
#
# Idempotent and safe to run on every setup.

set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'
info() { echo -e "${GREEN}[INFO]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }

if command -v pacman >/dev/null 2>&1; then
    info "pacman installs terraform, tflint, and packer from packages/arch/devops.workstation.txt. Skipping mise setup."
    exit 0
fi

if ! command -v mise &>/dev/null; then
    warn "mise not installed - skipping global tool setup"
    exit 0
fi

TOOLS=()
if [[ "$(uname -s)" == "Darwin" ]]; then
    iac_config="$(dirname "$0")/../tag-macos-workstation/config/mise/conf.d/iac-tools.toml"
    if [[ ! -f "$iac_config" ]]; then
        warn "$iac_config not found - skipping Mac IaC tool setup"
        exit 0
    fi

    # Parse name = "version" entries inside [tools] without bash 4 features so
    # macOS /bin/bash (3.2) can run this script.
    while IFS= read -r spec; do
        [[ -n "$spec" ]] && TOOLS+=("$spec")
    done < <(sed -n '/^\[tools\]/,/^\[/{
        /^\[/d
        s/^"\{0,1\}\([A-Za-z0-9:@/._-]\{1,\}\)"\{0,1\}[[:space:]]*=[[:space:]]*"\([^"]\{1,\}\)".*/\1@\2/p
    }' "$iac_config")

    # Guard empty array expansion because bash 3.2 treats it as unbound under set -u.
    if [[ ${#TOOLS[@]} -eq 0 ]]; then
        warn "No tools found in $iac_config - skipping Mac IaC tool setup"
        exit 0
    fi

    info "Installing Mac IaC mise tools: ${TOOLS[*]}"
    for tool in "${TOOLS[@]}"; do
        # Non-fatal because one unavailable tool must not abort the caller's setup.
        if mise --cd "$HOME" install "$tool"; then
            info "  $tool"
        else
            warn "  $tool failed - continuing"
        fi
    done
else
    # Workstation-tier tools. Laptops do not do IaC work.
    TOOLS=(
        "terraform@latest"
        "tflint@latest"
        "packer@latest"
    )

    info "Installing global mise tools: ${TOOLS[*]}"
    for tool in "${TOOLS[@]}"; do
        # Non-fatal: one unavailable tool must not abort the caller's setup.
        if mise use --global "$tool"; then
            info "  $tool"
        else
            warn "  $tool failed - continuing"
        fi
    done
fi

# Warn about brew-installed copies shadowing mise shims. Machines set up
# before this change have terraform/packer/tflint from Homebrew, and whichever
# comes first on PATH wins - which silently defeats per-project pinning.
brew_formulae="$(brew list --formula 2>/dev/null || true)"
for old in terraform tflint packer; do
    if grep -qx "$old" <<<"$brew_formulae"; then
        warn "Homebrew still has '$old' installed and it may shadow mise."
        warn "  Remove it with: brew uninstall $old"
    fi
done

info "Done"
