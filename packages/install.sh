#!/bin/bash
#
# Package Installation Script
#
# Installs packages based on OS and role.
# Does NOT manage dotfiles (use rcm for that).
#
# Usage:
#   ./install.sh              # Detect OS, install desktop packages
#   ./install.sh desktop      # Install desktop packages
#   ./install.sh server       # Install minimal server packages
#   ./install.sh --work       # Include work-specific apps (MS Office, etc.)
#   ./install.sh --personal   # Include personal-only apps (Rogue Amoeba, etc.)
#   ./install.sh --playground # Include testing/evaluation tools
#   ./install.sh --dry-run    # Show what would be installed
#   ./install.sh --cleanup    # Remove packages not in Brewfiles

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=false
ROLE="desktop"
INCLUDE_WORK=false
INCLUDE_PERSONAL=false
# Mixed ownership: an employer- or client-owned machine that may also be used
# personally. It gets the work tiers and --vendor stacks AND the personal tier.
INCLUDE_MIXED=false
# One file per product family: Brewfile.apps.work.<name> (macOS) and
# apps.work.<name>.txt (Arch). Listed here only for help and error text.
VENDOR_NAMES="m365, google, gemini, apple, aws, azure, oci, slack, zoom"
INCLUDE_PLAYGROUND=false
CLEANUP=false
VENDORS=()
STACKS=()

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1" >&2; }
debug() { echo -e "${BLUE}[DEBUG]${NC} $1"; }

# OS Detection

detect_os() {
    case "$(uname -s)" in
        Darwin) echo "macos" ;;
        Linux)  echo "linux" ;;
        *)      error "Unsupported OS: $(uname -s)"; exit 1 ;;
    esac
}

detect_distro() {
    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        . /etc/os-release
        echo "${ID:-unknown}"
    else
        echo "unknown"
    fi
}

# macOS (Homebrew)

# The `tailscale` command. Brewfile.apps.personal and Brewfile.server carry the app cask
# (tailscale-app), whose CLI lives inside the app bundle. Calling that binary through a
# symlink crashes with an unknown bundle identifier error, so ~/.local/bin/tailscale is
# a two-line wrapper that execs the real binary path. An old symlink made by this step
# is replaced; our own wrapper is rewritten to the same content; a foreign file or
# symlink at that path, or a tailscale command elsewhere on PATH, is left alone.
# Without the app there is nothing to wrap: the cask needs an administrator password.
link_tailscale_cli() {
    local app_cli=/Applications/Tailscale.app/Contents/MacOS/Tailscale
    local target="$HOME/.local/bin/tailscale" expected tmp link_dest
    expected=$(printf '#!/bin/sh\nexec %s "$@"\n' "$app_cli")
    if [[ -L $target ]]; then
        link_dest=$(readlink "$target")
        if [[ $link_dest != "$app_cli" ]]; then
            info "Kept symlink at ~/.local/bin/tailscale (not made by this installer)"
            return 0
        fi
    elif [[ -e $target ]]; then
        if printf '%s\n' "$expected" | cmp -s - "$target" 2>/dev/null && [[ -x $target ]]; then
            info "tailscale wrapper already installed at ~/.local/bin/tailscale"
            return 0
        fi
        if ! printf '%s\n' "$expected" | cmp -s - "$target" 2>/dev/null; then
            info "Kept file at ~/.local/bin/tailscale (not made by this installer)"
            return 0
        fi
    elif command -v tailscale >/dev/null 2>&1; then
        info "Kept tailscale command already on PATH ($(command -v tailscale))"
        return 0
    fi
    if [[ ! -x $app_cli ]]; then
        warn "No tailscale command and no Tailscale.app: install the tailscale-app cask (Brewfile.apps.personal)"
        return 0
    fi
    mkdir -p "$HOME/.local/bin"
    tmp=$(mktemp "$HOME/.local/bin/.tailscale.XXXXXX") || return 1
    if printf '%s\n' "$expected" >"$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$target"; then
        info "Installed ~/.local/bin/tailscale wrapper for the Tailscale app's CLI"
    else
        rm -f "$tmp"
        warn "Could not write ~/.local/bin/tailscale wrapper"
        return 1
    fi
}

# Per-entry fallback for a Brewfile that `brew bundle` refused as a whole.
#
# WHY THIS EXISTS. `brew bundle` pre-fetches every download in a file BEFORE
# installing any of it. If one download fails, it aborts the entire file and
# installs NOTHING - while printing a green checkmark for each of the downloads
# that DID succeed. On an Intel Mac that cost 54 apps: a 500 on the whatsapp cask took
# down all of Brewfile.apps, and a 404 on cheatsheet took down all of
# Brewfile.apps.workstation. The log read like success.
#
# There is no brew flag for "keep going" (HOMEBREW_BUNDLE_CASK_SKIP only skips
# names you already know are broken). So when the batch fails, retry the file
# one entry at a time: a single dead upstream URL then costs exactly that one
# package instead of the other 36 in the file.
FAILED_PKGS=()

# Repair directories inside the Homebrew prefix that Homebrew can no longer
# write to.
#
# INTEL-SPECIFIC IN PRACTICE. On Apple Silicon the prefix is /opt/homebrew and
# belongs to Homebrew alone. On Intel it is /usr/local, which is SHARED with
# anything else that installs there - so a cask whose pkg payload runs as root
# (adguard, box-drive, google-drive, onedrive all do) can create a root-owned
# directory that every later `brew install` then refuses to write to.
#
# One such directory, /usr/local/share/man/man8, failed five packages
# across two Brewfiles. Homebrew prints the chown to run and gives up; since
# the caller already holds sudo, just do it.
fix_brew_prefix_permissions() {
    local prefix=""
    command -v brew >/dev/null 2>&1 && prefix="$(brew --prefix 2>/dev/null || true)"
    [[ -z "$prefix" || ! -d "$prefix" ]] && return 0

    local bad=()
    local d
    # Only the share/ tree: that is where third-party pkg payloads collide with
    # Homebrew. Deliberately NOT a blanket chown of the whole prefix.
    #
    # Test writability with `[ -w ]`, NOT `find -writable`: -writable is a GNU
    # extension and BSD find rejects it with "unknown primary or operator",
    # returning nothing. That made this whole function a silent no-op - it
    # found zero bad directories and returned 0 while man8 stayed root-owned.
    while IFS= read -r d; do
        [[ -n "$d" && ! -w "$d" ]] && bad+=("$d")
    done < <(find "$prefix/share" -type d 2>/dev/null || true)

    [[ ${#bad[@]} -eq 0 ]] && return 0

    warn "${#bad[@]} directory(ies) in $prefix are not writable by $USER:"
    printf '       %s\n' "${bad[@]}"
    if [[ "$DRY_RUN" == "true" ]]; then
        debug "Would chown them to $USER"
        return 0
    fi
    if [[ -n "${SUDO_ASKPASS:-}" ]] || sudo -n true 2>/dev/null; then
        sudo ${SUDO_ASKPASS:+-A} chown -R "$USER" "${bad[@]}" \
            && info "Ownership repaired - continuing" \
            || warn "chown failed; some packages will not install"
    else
        warn "No cached sudo - fix by hand, then re-run:"
        printf '       sudo chown -R %s %s\n' "$USER" "${bad[*]}"
    fi
}

# Per-machine skip list. PACKAGES_SKIP holds space-separated brew or cask
# tokens that this machine must never get from a shared Brewfile (one machine
# runs podman instead of Docker Desktop, say). The shared files stay
# untouched: each one is copied to a temp dir under its own name, minus the
# skipped lines, and that copy is what gets installed. The copy keeps the
# basename so every log line and FAILED_PKGS entry still names the real file.
# Prints the path to install from; the original when nothing is skipped.
apply_skip_list() {
    local brewfile="$1"
    if [[ -z "${PACKAGES_SKIP:-}" ]]; then
        echo "$brewfile"
        return
    fi
    local tmpdir out skipped="" name line
    tmpdir="$(mktemp -d)"
    out="$tmpdir/$(basename "$brewfile")"
    : > "$out"
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^[[:space:]]*(brew|cask)[[:space:]]+\"([^\"]+)\" ]]; then
            name="${BASH_REMATCH[2]}"
            # bare token, so homebrew/cask/foo matches a skip entry of foo
            if [[ " $PACKAGES_SKIP " == *" ${name##*/} "* ]]; then
                skipped="$skipped ${name##*/}"
                continue
            fi
        fi
        printf '%s\n' "$line" >> "$out"
    done < "$brewfile"
    # stderr: stdout is the path the caller captures
    [[ -n "$skipped" ]] && info "Skipping on this machine:$skipped" >&2
    echo "$out"
}

install_brewfile_individually() {
    local brewfile="$1"
    warn "brew bundle aborted on $(basename "$brewfile") - retrying entry by entry"
    warn "so one broken download cannot take the rest of the file with it"

    local kind name rest
    # Read the file rather than piping into the loop: a pipeline would run the
    # loop in a subshell and FAILED_PKGS would not survive it.
    #
    # `< /dev/null` on each brew call is LOAD-BEARING. brew install reads stdin,
    # and inside a `while read` loop that stdin is the loop's own input - so it
    # swallows the remaining entries and the loop just ends early. It cost 8
    # packages here and looked exactly like a file with fewer lines in it: no
    # error, no warning, the loop simply stopped after 1password-cli.
    #
    # The `brew list` guard is LOAD-BEARING. `brew install` on an ALREADY
    # INSTALLED cask exits non-zero ("Cask 'x' is already installed"), so
    # without this every package the batch had already handled was recorded as
    # a failure: the first version of this reported 39 broken packages when
    # only 5 were, naming Chrome, Discord and Dropbox as failed while they sat
    # installed on disk. A verification that cries wolf is worse than none.
    while read -r kind name rest; do
        case "$kind" in
            brew)
                name="${name//\"/}"
                brew list --formula "$name" >/dev/null 2>&1 && continue
                brew install --formula "$name" </dev/null >/dev/null 2>&1 \
                    || FAILED_PKGS+=("formula $name") ;;
            cask)
                name="${name//\"/}"
                # match on the bare token: a fully-qualified name like
                # homebrew/cask/onedrive is listed by brew as just "onedrive"
                brew list --cask "${name##*/}" >/dev/null 2>&1 && continue
                brew install --cask "$name" </dev/null >/dev/null 2>&1 \
                    || FAILED_PKGS+=("cask $name") ;;
        esac
    done < <(grep -E '^[[:space:]]*(brew|cask) "' "$brewfile" | tr -d ',')

    # Mac App Store entries. These MUST be retried here too: when brew bundle
    # aborts a file, it aborts before reaching them, so leaving them out of the
    # fallback meant a file with one bad cask never installed ANY of its App
    # Store apps either.
    #
    # mas needs sudo (the caller holds it) and can only install apps already
    # associated with the Apple ID - a failure here is usually "open the App
    # Store and Get it once", not something a retry fixes.
    command -v mas >/dev/null 2>&1 || return 0
    local mas_id mas_name mas_line
    while read -r mas_line; do
        mas_id="${mas_line##*id:}"
        mas_id="$(echo "$mas_id" | tr -cd '0-9')"
        [[ -z "$mas_id" ]] && continue
        mas_name="$(echo "$mas_line" | sed -E 's/^[[:space:]]*mas "([^"]+)".*/\1/')"
        # A here-string, not a pipe: under pipefail grep -q can exit before mas
        # finishes writing, and the pipe then reports failure for a found app.
        grep -q "^$mas_id " <<<"$(mas list 2>/dev/null)" && continue
        mas install "$mas_id" </dev/null >/dev/null 2>&1 \
            || FAILED_PKGS+=("app $mas_name ($mas_id) - may need a one-time 'Get' in the App Store")
    done < <(grep -E '^[[:space:]]*mas ' "$brewfile")
}

install_macos() {
    local role="$1"

    if ! command -v brew &>/dev/null; then
        error "Homebrew not installed. Install it first:"
        echo '  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
        exit 1
    fi

    fix_brew_prefix_permissions

    # Rosetta 2 on Apple Silicon: some casks still ship x86-64 installer stubs
    # (thinkorswim's install4j launcher dies with "Bad CPU type in executable"),
    # and without Rosetta the cask fails, not the app. Probe by
    # asking the loader itself - `arch -x86_64 true` succeeds only when the
    # translator is actually installed. Needs root; uses the held askpass
    # credential when setup.sh provides one, and warns rather than aborting
    # the chain when it cannot install.
    if [[ "$(uname -m)" == "arm64" ]] && ! arch -x86_64 /usr/bin/true 2>/dev/null; then
        info "Installing Rosetta 2 (x86-64 installer stubs need it)..."
        if [[ "$DRY_RUN" == "false" ]]; then
            sudo ${SUDO_ASKPASS:+-A} softwareupdate --install-rosetta --agree-to-license \
                || warn "Rosetta 2 install failed - x86-64 casks (thinkorswim) will fail"
        else
            debug "Would run: softwareupdate --install-rosetta --agree-to-license"
        fi
    fi

    # Adopt apps that are already in /Applications rather than failing on them.
    # A hand-installed app (1Password here) otherwise blocks its cask on EVERY
    # run forever - brew refuses to overwrite an artifact it does not own, so
    # the machine can never converge. --adopt leaves the app bundle untouched. It
    # refuses an app whose version differs from the cask's, except for a cask
    # marked auto_updates, which it adopts whatever version is there.
    export HOMEBREW_CASK_OPTS="${HOMEBREW_CASK_OPTS:-} --adopt"

    info "Updating Homebrew..."
    if [[ "$DRY_RUN" == "false" ]]; then
        brew update
    else
        debug "Would run: brew update"
    fi

    # Build list of Brewfiles to install
    # laptop      = essentials of every category
    # workstation = essentials + *.workstation tiers (desktop is an alias)
    # server      = self-contained minimal set only
    local brewfiles=()

    if [[ "$role" == "server" ]]; then
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.server")
    else
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.core")
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.dev")
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.ai")
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.apps")
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.font")
    fi

    if [[ "$role" == "workstation" || "$role" == "desktop" ]]; then
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.dev.workstation")
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.apps.workstation")
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.devops")
    fi

    # Ownership tiers the same way roles do: the bare file is the essentials
    # set for any machine, *.workstation adds the heavy tier on a desk.
    local heavy=false
    [[ "$role" == "workstation" || "$role" == "desktop" ]] && heavy=true

    if [[ "$INCLUDE_WORK" == "true" ]]; then
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.apps.work")
        [[ "$heavy" == "true" ]] && brewfiles+=("$SCRIPT_DIR/macos/Brewfile.apps.work.workstation")

        # Vendor stacks: client-specific, opt-in per machine, work or mixed only.
        # Length-guarded: /bin/bash on macOS is 3.2, where expanding an empty
        # array under `set -u` is a fatal "unbound variable".
        if [[ ${#VENDORS[@]} -gt 0 ]]; then
            for vendor in "${VENDORS[@]}"; do
                local vendor_file="$SCRIPT_DIR/macos/Brewfile.apps.work.$vendor"
                if [[ -f "$vendor_file" ]]; then
                    brewfiles+=("$vendor_file")
                else
                    warn "Unknown vendor '$vendor' (no $(basename "$vendor_file"))"
                fi
            done
        fi
    fi

    # The personal tier goes to every machine that is NOT work, not only to
    # --personal ones. Machines set up before ownership existed never recorded
    # one, and gating on --personal would make their next run silently stop
    # delivering everything that moved into the personal files. Servers keep
    # their self-contained set.
    # A mixed machine is work AND personal, so it gets this tier as well.
    if [[ ( "$INCLUDE_WORK" != "true" || "$INCLUDE_MIXED" == "true" ) && "$role" != "server" ]]; then
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.ai.personal")
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.apps.personal")
        [[ "$heavy" == "true" ]] && brewfiles+=("$SCRIPT_DIR/macos/Brewfile.apps.personal.workstation")
    fi

    if [[ "$INCLUDE_PLAYGROUND" == "true" ]]; then
        brewfiles+=("$SCRIPT_DIR/macos/Brewfile.playground")
    fi

    # Interest stacks: opt-in per machine, independent of BOTH role and
    # ownership. Third axis alongside role and ownership, and a sibling of the
    # vendor axis - the difference is that vendors are work-only, while a stack
    # is a personal-interest cluster that any machine may want.
    #
    # These exist because clusters like the creative suite and local AI were
    # buried inside the shared *.workstation files, so a workstation that
    # wanted docker and betterdisplay but not Affinity and ollama had no flag
    # combination that expressed it.
    #
    # Length-guarded: /bin/bash on macOS is 3.2, where expanding an empty array
    # under `set -u` is a fatal "unbound variable".
    if [[ ${#STACKS[@]} -gt 0 ]]; then
        for stack in "${STACKS[@]}"; do
            local stack_file="$SCRIPT_DIR/macos/Brewfile.stack.$stack"
            if [[ -f "$stack_file" ]]; then
                brewfiles+=("$stack_file")
            else
                warn "Unknown stack '$stack' (no $(basename "$stack_file"))"
            fi
        done
    fi

    # Homebrew 6+ loads no formula, cask or command of a non-official tap until it is
    # trusted, and an untrusted entry aborts the whole Brewfile (Brewfile.core). Trust here,
    # in the setup script, what the selected Brewfiles take from a tap: `tap "a/b"` taps it,
    # and `brew "a/b/c"` or `cask "a/b/c"` (two slashes: a tap entry) trusts that one formula
    # or cask, never the whole tap. The Brewfile.core note says never to rely on the bundle
    # to do it. Older Homebrew has no `brew trust` and needs none of this, so a failure is a
    # warning, not a stop.
    local entry kind name
    while IFS= read -r entry; do
        [[ -n $entry ]] || continue
        kind=${entry%% *}; name=${entry#*\"}; name=${name%\"}
        if [[ "$DRY_RUN" == "false" ]]; then
            case $kind in
                tap) brew tap "$name" >/dev/null 2>&1 || warn "Could not tap $name" ;;
                brew|cask)
                    # brew trust takes --formula for a brew entry and --cask for a cask.
                    [[ $kind == brew ]] && kind=formula
                    if brew trust "--$kind" "$name" 2>/dev/null; then
                        info "Trusted $kind $name"
                    else
                        warn "Could not trust $kind $name (Homebrew without 'brew trust'?)"
                    fi
                    ;;
            esac
        else
            case $kind in
                tap) debug "Would run: brew tap $name" ;;
                brew) debug "Would run: brew trust --formula $name" ;;
                cask) debug "Would run: brew trust --cask $name" ;;
            esac
        fi
    done <<<"$(grep -h -E '^(tap|brew|cask) "[^"]+"' "${brewfiles[@]}" 2>/dev/null |
               awk -F'"' '$1 ~ /^tap/ || ($2 ~ /^[^\/]+\/[^\/]+\/[^\/]+$/ && $2 !~ /^homebrew\//) { print ($1 ~ /^tap/ ? "tap" : $1 ~ /^cask/ ? "cask" : "brew") " \"" $2 "\""; }' || true)"
    for brewfile in "${brewfiles[@]}"; do
        if [[ -f "$brewfile" ]]; then
            info "Installing from $(basename "$brewfile")..."
            brewfile="$(apply_skip_list "$brewfile")"
            if [[ "$DRY_RUN" == "false" ]]; then
                # `|| true` keeps a bad file from killing the run, but it is not
                # enough on its own - see install_brewfile_individually.
                brew bundle --file="$brewfile" || \
                    install_brewfile_individually "$brewfile"
            else
                debug "Would run: brew bundle --file=$brewfile"
            fi
        else
            warn "Brewfile not found: $brewfile"
        fi
    done

    if [[ ${#FAILED_PKGS[@]} -gt 0 ]]; then
        echo ""
        warn "The following ${#FAILED_PKGS[@]} package(s) could NOT be installed:"
        printf '       %s\n' "${FAILED_PKGS[@]}"
        warn "Everything else in those files DID install (per-entry fallback)."
    fi

    # The tailscale command, once the cask above may have put the app in place.
    if [[ "$DRY_RUN" == "false" ]]; then
        link_tailscale_cli || warn "tailscale wrapper incomplete"
    elif [[ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]] && ! command -v tailscale >/dev/null 2>&1; then
        debug "Would install ~/.local/bin/tailscale wrapper execing the Tailscale app CLI"
    fi

    # Alacritty comes from its GitHub release, not a cask: Homebrew disabled
    # the cask on 2026-09-01 (upstream will not notarize), so `cask "alacritty"`
    # now fails on a fresh machine. Servers get no terminal emulators, same as
    # Brewfile.dev.
    if [[ "$role" != "server" ]]; then
        if [[ "$DRY_RUN" == "false" ]]; then
            "$SCRIPT_DIR/../scripts/setup-alacritty.sh" || warn "alacritty install incomplete"
        else
            debug "Would run: scripts/setup-alacritty.sh"
        fi
    fi

    # Claude Code comes from the native installer on every role, servers
    # included - no Brewfile carries the cask any more.
    if [[ "$DRY_RUN" == "false" ]]; then
        "$SCRIPT_DIR/../scripts/setup-claude-code.sh" || warn "Claude Code install incomplete"
    else
        debug "Would run: scripts/setup-claude-code.sh"
    fi

    # Show manual install instructions
    # Note: `|| true` is load-bearing. Under `set -o pipefail` a grep that
    # matches nothing returns 1 and aborts the whole run - which is exactly
    # what happened when this file held only comments.
    if [[ -f "$SCRIPT_DIR/macos/manual-install.txt" ]]; then
        local manual
        manual="$(grep -v '^#' "$SCRIPT_DIR/macos/manual-install.txt" | grep -v '^$' | head -10 || true)"
        if [[ -n "$manual" ]]; then
            echo ""
            info "Manual installation required for some apps:"
            echo "$manual"
            echo "  See: $SCRIPT_DIR/macos/manual-install.txt"
        fi
    fi
}

cleanup_macos() {
    info "Checking for packages not in Brewfiles..."

    # A combined Brewfile of this run's own, in a private file. A fixed path
    # under /tmp lets a second checkout - or any other local process - replace
    # the list between the preview and the removal, and a symlink planted there
    # turns the write into an overwrite of whatever it points at.
    local combined_brewfile
    if ! combined_brewfile="$(mktemp "${TMPDIR:-/tmp}/Brewfile.combined.XXXXXX")"; then
        warn "Could not create a private Brewfile - cleanup skipped"
        return 1
    fi

    # A list that is missing or empty puts every installed package up for
    # removal, so refusing to guess is the only safe answer.
    local sources=("$SCRIPT_DIR"/macos/Brewfile.*)
    if [[ ! -f ${sources[0]} ]] || ! cat "${sources[@]}" > "$combined_brewfile" ||
       [[ ! -s $combined_brewfile ]]; then
        warn "Could not build a combined Brewfile from $SCRIPT_DIR/macos - cleanup skipped"
        rm -f "$combined_brewfile"
        return 1
    fi

    if [[ "$DRY_RUN" == "false" ]]; then
        info "Packages that would be removed:"
        # With </dev/null brew only lists and exits 1 when there is something to
        # remove. Accept that one exit code, and only with a "Would ..." list.
        local preview rc=0
        preview="$(brew bundle cleanup --file="$combined_brewfile" </dev/null)" || rc=$?
        printf '%s\n' "$preview"
        if [[ $rc -ne 0 && ( $rc -ne 1 || $preview != *"Would "* ) ]]; then
            warn "The preview failed - nothing was removed"
            rm -f "$combined_brewfile"
            return 1
        fi
        echo ""
        read -p "Remove these packages? [y/N] " -n 1 -r
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            brew bundle cleanup --file="$combined_brewfile" --force
        fi
    else
        debug "Would check: brew bundle cleanup --file=$combined_brewfile"
        brew bundle cleanup --file="$combined_brewfile" </dev/null 2>/dev/null || true
    fi

    rm -f "$combined_brewfile"
}

# Linux (apt/pacman)

install_linux() {
    local role="$1"
    local distro
    distro="$(detect_distro)"

    info "Detected distro: $distro"

    case "$distro" in
        ubuntu|debian|pop|linuxmint)
            install_apt "$role"
            ;;
        fedora|rhel|centos|rocky|almalinux)
            install_dnf "$role"
            ;;
        arch|manjaro|endeavouros)
            install_pacman "$role"
            ;;
        *)
            error "Unsupported distro: $distro"
            error "Supported: ubuntu, debian, fedora, arch (and derivatives)"
            exit 1
            ;;
    esac
}

install_apt() {
    local role="$1"
    local pkg_file

    if [[ "$role" == "server" ]]; then
        pkg_file="$SCRIPT_DIR/debian/server.txt"
    else
        pkg_file="$SCRIPT_DIR/debian/desktop.txt"
    fi

    if [[ ! -f "$pkg_file" ]]; then
        error "Package list not found: $pkg_file"
        exit 1
    fi

    local packages
    packages=$(grep -v '^#' "$pkg_file" | grep -v '^$' | tr '\n' ' ')

    info "Installing packages from $(basename "$pkg_file")..."

    if [[ "$DRY_RUN" == "false" ]]; then
        sudo apt-get update
        # shellcheck disable=SC2086
        sudo apt-get install -y $packages
    else
        debug "Would run: sudo apt-get update"
        debug "Would run: sudo apt-get install -y $packages"
    fi
}

install_dnf() {
    local role="$1"
    local pkg_file

    local distro_dir="$SCRIPT_DIR/fedora"
    if [[ ! -d "$distro_dir" ]]; then
        warn "No fedora/ directory found, falling back to debian/"
        distro_dir="$SCRIPT_DIR/debian"
    fi

    if [[ "$role" == "server" ]]; then
        pkg_file="$distro_dir/server.txt"
    else
        pkg_file="$distro_dir/desktop.txt"
    fi

    if [[ ! -f "$pkg_file" ]]; then
        error "Package list not found: $pkg_file"
        exit 1
    fi

    local packages
    packages=$(grep -v '^#' "$pkg_file" | grep -v '^$' | tr '\n' ' ')

    info "Installing packages from $(basename "$pkg_file")..."

    if [[ "$DRY_RUN" == "false" ]]; then
        # shellcheck disable=SC2086
        sudo dnf install -y $packages
    else
        debug "Would run: sudo dnf install -y $packages"
    fi
}

install_pacman() {
    local role="$1"

    # Detect AUR helper first
    local aur_helper=""
    if command -v yay &>/dev/null; then
        aur_helper="yay"
    elif command -v paru &>/dev/null; then
        aur_helper="paru"
    fi

    # Use AUR helper for everything if available (can install both official and AUR)
    local pkg_manager="${aur_helper:-pacman}"

    if [[ -z "$aur_helper" ]]; then
        warn "No AUR helper (yay/paru) found. Some packages may fail."
    fi

    # Helper to install a package file
    install_pkg_file() {
        local pkg_file="$1"
        [[ -f "$pkg_file" ]] && install_packages_from_file "$pkg_file" "$pkg_manager"
    }

    # Core packages (always)
    install_pkg_file "$SCRIPT_DIR/arch/core.txt"

    # laptop      = essentials of every category
    # workstation = essentials + *.workstation tiers (desktop is an alias)
    # server      = core + server.txt only
    if [[ "$role" != "server" ]]; then
        install_pkg_file "$SCRIPT_DIR/arch/dev.txt"
        install_pkg_file "$SCRIPT_DIR/arch/apps.txt"
        install_pkg_file "$SCRIPT_DIR/arch/ai.txt"
        install_pkg_file "$SCRIPT_DIR/arch/font.txt"
        install_pkg_file "$SCRIPT_DIR/arch/devops.txt"
        install_pkg_file "$SCRIPT_DIR/arch/shell.txt"
    fi

    if [[ "$role" == "workstation" || "$role" == "desktop" ]]; then
        install_pkg_file "$SCRIPT_DIR/arch/dev.workstation.txt"
        install_pkg_file "$SCRIPT_DIR/arch/apps.workstation.txt"
        install_pkg_file "$SCRIPT_DIR/arch/ai.workstation.txt"
        install_pkg_file "$SCRIPT_DIR/arch/devops.workstation.txt"

        # LM Studio ships as a self-updating AppImage, not an AUR package -
        # see docs/arch.md. Needs fuse2 from ai.workstation.txt. Optional, so
        # an incomplete desktop integration is reported and the install goes on.
        if [[ "$DRY_RUN" == "true" ]]; then
            echo "(dry-run: would run scripts/install-lmstudio-appimage.sh)"
        else
            "$SCRIPT_DIR/../scripts/install-lmstudio-appimage.sh" ||
                warn "LM Studio setup incomplete (see above)"
        fi
    fi

    if [[ "$role" == "server" ]]; then
        install_pkg_file "$SCRIPT_DIR/arch/server.txt"
    fi

    # Ownership tiers like roles do - see the macOS branch for the rationale.
    local heavy=false
    [[ "$role" == "workstation" || "$role" == "desktop" ]] && heavy=true

    if [[ "$INCLUDE_WORK" == "true" ]]; then
        install_pkg_file "$SCRIPT_DIR/arch/apps.work.txt"
        [[ "$heavy" == "true" ]] && install_pkg_file "$SCRIPT_DIR/arch/apps.work.workstation.txt"

        # Vendor stacks - see the macOS branch for the bash 3.2 length guard.
        if [[ ${#VENDORS[@]} -gt 0 ]]; then
            for vendor in "${VENDORS[@]}"; do
                local vendor_file="$SCRIPT_DIR/arch/apps.work.$vendor.txt"
                if [[ -f "$vendor_file" ]]; then
                    install_pkg_file "$vendor_file"
                else
                    warn "Unknown vendor '$vendor' (no $(basename "$vendor_file"))"
                fi
            done
        fi
    fi

    # Every non-work machine, plus mixed ones - see the macOS branch for why
    # not --personal only.
    if [[ ( "$INCLUDE_WORK" != "true" || "$INCLUDE_MIXED" == "true" ) && "$role" != "server" ]]; then
        install_pkg_file "$SCRIPT_DIR/arch/apps.personal.txt"
        [[ "$heavy" == "true" ]] && install_pkg_file "$SCRIPT_DIR/arch/apps.personal.workstation.txt"
    fi

    if [[ "$INCLUDE_PLAYGROUND" == "true" ]]; then
        install_pkg_file "$SCRIPT_DIR/arch/playground.txt"
    fi

    # Interest stacks - see the macOS branch for the rationale and the bash 3.2
    # length guard. No arch stack lists exist yet; --stack on Linux warns
    # rather than silently installing nothing.
    if [[ ${#STACKS[@]} -gt 0 ]]; then
        for stack in "${STACKS[@]}"; do
            local stack_file="$SCRIPT_DIR/arch/stack.$stack.txt"
            if [[ -f "$stack_file" ]]; then
                install_pkg_file "$stack_file"
            else
                warn "Unknown stack '$stack' (no $(basename "$stack_file"))"
            fi
        done
    fi
}

# Install packages from a file with idempotent checks and nice output
install_packages_from_file() {
    local pkg_file="$1"
    local pkg_manager="$2"  # pacman, yay, or paru
    local file_name
    file_name=$(basename "$pkg_file" .txt)

    # Read packages from file (ignore comments and empty lines)
    local packages=()
    while IFS= read -r line; do
        # Remove comments (everything after #) and trim whitespace
        line=$(echo "$line" | sed 's/#.*//' | xargs)
        [[ -n "$line" ]] && packages+=("$line")
    done < "$pkg_file"

    if [[ ${#packages[@]} -eq 0 ]]; then
        return
    fi

    # Check which packages are already installed
    local installed=()
    local to_install=()

    for pkg in "${packages[@]}"; do
        # legcord and telegram-desktop have repository builds, while legcord-bin
        # and telegram-desktop-bin are -bin AUR names. Installing the -bin package
        # beside its repository package conflicts, so this check recognizes
        # the already-installed repository package but replaces nothing.
        if pacman -Q "$pkg" &>/dev/null || { [[ "$pkg" == *-bin ]] && pacman -Q "${pkg%-bin}" &>/dev/null; }; then
            installed+=("$pkg")
        else
            to_install+=("$pkg")
        fi
    done

    # Display status
    echo ""
    echo "=== ${file_name^} Packages ==="

    if [[ ${#installed[@]} -gt 0 ]]; then
        echo "Already installed:"
        for pkg in "${installed[@]}"; do
            echo "  • $pkg"
        done
    fi

    if [[ ${#to_install[@]} -eq 0 ]]; then
        echo "Nothing to install."
        return
    fi

    echo ""
    echo "Installing:"
    for pkg in "${to_install[@]}"; do
        echo "  • $pkg"
    done

    if [[ "$DRY_RUN" == "true" ]]; then
        echo "(dry-run: would install ${#to_install[@]} packages)"
        return
    fi

    # Install missing packages
    echo ""
    case "$pkg_manager" in
        pacman)
            sudo pacman -S --noconfirm --needed "${to_install[@]}"
            ;;
        yay)
            yay -S --noconfirm --needed "${to_install[@]}"
            ;;
        paru)
            paru -S --noconfirm --needed "${to_install[@]}"
            ;;
    esac
}

# Main

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS] [ROLE]

Install packages based on OS and role.

ROLE:
  laptop      Essentials of every category (light machines, e.g. MacBook Air)
  workstation Essentials + heavy *.workstation tiers (docker, k8s, local AI, ...)
  desktop     Alias for workstation (default)
  server      Self-contained minimal set (headless / always-on machines)

OPTIONS:
  --work        Include work-specific apps
  --vendor NAME Include a client vendor stack (repeatable, needs --work
                or --mixed):
                $VENDOR_NAMES
  --stack NAME  Include an interest stack (repeatable, any role/ownership):
                containers, creative, finance, localai, mail
  --personal    Mark the machine personal. The personal tier installs on
                every machine that is not --work, so this is the default
  --mixed       Employer- or client-owned machine that is also used
                personally: work tiers and --vendor stacks plus the
                personal tier
  --playground  Include testing/evaluation tools
  --cleanup     Remove packages not in Brewfiles (macOS only)
  --dry-run     Show what would be installed without installing
  --check       Alias for --dry-run
  -h, --help    Show this help

ENVIRONMENT:
  PACKAGES_SKIP Space-separated brew or cask tokens to leave out of every
                shared Brewfile on this machine (per-machine override)

PACKAGE STRUCTURE:

  macOS (Brewfiles):
    Brewfile.core             Essential CLI tools
    Brewfile.dev              Development essentials
    Brewfile.dev.workstation  Heavy dev tools (docker, k8s, languages)
    Brewfile.ai               AI agents every machine gets (work included)
    Brewfile.ai.personal      Other AI agents + desktop apps (non-work)
    Brewfile.apps             GUI apps every machine gets (work included)
    Brewfile.apps.workstation Full GUI app suite
    Brewfile.font             Nerd Fonts
    Brewfile.devops           DevOps tools (workstation only)
    Brewfile.server           Minimal server set (server role only)
    Brewfile.apps.work        Work-specific apps (--work flag)
    Brewfile.apps.work.workstation        Heavy work apps (--work on workstation)
    Brewfile.apps.work.<vendor>  Client vendor stack (--vendor NAME)
    Brewfile.apps.personal    Personal apps (every non-work machine)
    Brewfile.apps.personal.workstation    Heavy personal apps (non-work workstation)
    Brewfile.playground       Testing/evaluation tools (--playground flag)
    Brewfile.stack.containers Docker Desktop, lazydocker (--stack containers)
    Brewfile.stack.creative   Affinity/krita/audio/ArtCraft/CAD (--stack creative)
    Brewfile.stack.finance    tradingview, thinkorswim, beancount (--stack finance)
    Brewfile.stack.localai    ollama, lm-studio, mstystudio, trae (--stack localai)
    Brewfile.stack.mail       Canary Mail (--stack mail)

  Arch Linux:
    core.txt                  Essential CLI tools (always installed)
    dev.txt / *.workstation   Development tools (essentials / heavy)
    shell.txt                 Shell enhancements (AUR: starship, atuin, etc.)
    apps.txt / *.workstation  Desktop applications
    server.txt                Server-specific (minimal)
    playground.txt            Testing/evaluation tools (--playground flag)

Examples:
  $(basename "$0") laptop           # Essentials only (light machine)
  $(basename "$0") workstation      # Everything
  $(basename "$0") server           # Install server packages
  $(basename "$0") --work           # Include work apps (work machine)
  $(basename "$0") --personal       # Include personal apps (personal machine)
  $(basename "$0") --playground     # Include testing tools
  $(basename "$0") workstation --personal --stack finance   # No creative, no local AI
  $(basename "$0") --dry-run        # Preview installation
  $(basename "$0") --cleanup        # Remove unlisted packages
EOF
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run|--check)
                DRY_RUN=true
                shift
                ;;
            --work)
                INCLUDE_WORK=true
                shift
                ;;
            --personal)
                INCLUDE_PERSONAL=true
                shift
                ;;
            --mixed)
                INCLUDE_WORK=true
                INCLUDE_MIXED=true
                shift
                ;;
            --playground)
                INCLUDE_PLAYGROUND=true
                shift
                ;;
            --vendor)
                [[ -z "${2:-}" ]] && { error "--vendor needs a name ($VENDOR_NAMES)"; exit 1; }
                # microsoft was split by product into m365 (mail, Office,
                # Teams) and azure. Machines that persisted the old name keep
                # getting the suite, with a nudge to re-run with the new one.
                if [[ "$2" == "microsoft" ]]; then
                    warn "--vendor microsoft is now --vendor m365 (Azure is --vendor azure)"
                    VENDORS+=("m365")
                else
                    VENDORS+=("$2")
                fi
                shift 2
                ;;
            --stack)
                [[ -z "${2:-}" ]] && { error "--stack needs a name (containers, creative, finance, localai, mail)"; exit 1; }
                STACKS+=("$2")
                shift 2
                ;;
            --cleanup)
                CLEANUP=true
                shift
                ;;
            desktop|laptop|workstation|server)
                ROLE="$1"
                shift
                ;;
            --laptop|--workstation|--server)
                ROLE="${1#--}"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                error "Unknown argument: $1"
                usage
                exit 1
                ;;
        esac
    done

    local os
    os="$(detect_os)"

    echo "============================================="
    echo "Package Installation"
    echo "============================================="
    echo "OS:               $os"
    echo "Role:             $ROLE"
    echo "Include work:     $INCLUDE_WORK"
    echo "Include personal: $INCLUDE_PERSONAL"
    echo "Mixed ownership:  $INCLUDE_MIXED"
    echo "Skip list:        ${PACKAGES_SKIP:-none}"
    echo "Include playground: $INCLUDE_PLAYGROUND"
    echo "Vendors:          ${VENDORS[*]:-none}"
    echo "Stacks:           ${STACKS[*]:-none}"
    echo "Cleanup:          $CLEANUP"
    echo "Dry-run:          $DRY_RUN"
    echo "============================================="
    echo ""

    if [[ "$CLEANUP" == "true" ]]; then
        if [[ "$os" == "macos" ]]; then
            cleanup_macos
        else
            error "Cleanup only supported on macOS"
            exit 1
        fi
    else
        case "$os" in
            macos) install_macos "$ROLE" ;;
            linux) install_linux "$ROLE" ;;
        esac

        # Global mise-managed tools (workstation only - laptops do no IaC work)
        if [[ "$ROLE" == "workstation" || "$ROLE" == "desktop" ]]; then
            if [[ "$DRY_RUN" == "false" ]]; then
                "$SCRIPT_DIR/../scripts/setup-mise-tools.sh" || warn "mise tool setup incomplete"
            else
                debug "Would run: scripts/setup-mise-tools.sh"
            fi
        fi
    fi

    echo ""
    info "Done!"
}

# Only run main if executed directly (not sourced)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
