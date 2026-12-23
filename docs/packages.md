---
title: Packages
nav_order: 3
---

# Package Management

Packages are separate from dotfiles. `install.sh` handles everything.

## Roles

Every machine picks one role (macOS and Linux alike):

| Role | Meaning | Example machines |
| ------------- | -------------------------------------------------- | ---------------------- |
| `laptop` | Essentials of every category, nothing heavy | MacBook Air, elite |
| `workstation` | Essentials + heavy `.workstation` tiers | plutus, desktop Macs |
| `desktop` | Alias for `workstation` (default) | |
| `server` | Self-contained minimal set, CLI-focused | old M1 MacBooks |

## Ownership

Independent of role, a machine can also be personal or work. Ownership tiers
the same way roles do, so all four combinations are meaningful:

|                 | `--personal`                          | `--work`                     |
| --------------- | ------------------------------------- | ---------------------------- |
| **laptop**      | `apps.personal`                       | `apps.work`                  |
| **workstation** | `apps.personal` + `.workstation`      | `apps.work` + `.workstation` |

The bare file is the light set any such machine gets; `.workstation` adds the
heavy tier that only belongs on a desk. Some cells are legitimately near-empty -
that is a real answer, not a gap to pad out.

**The personal tier installs on every machine that is not `--work`**, not only
on `--personal` ones. Machines set up before ownership existed never recorded
one, and the personal files now hold most of the old shared essentials (Slack,
Zoom, Signal, Obsidian, the App Store apps, the non-Claude AI agents). Gating
them on `--personal` would make a bare re-run on such a machine silently stop
delivering all of it. A work machine gets only the shared files, which are kept
to what a client-owned laptop can carry. Servers get no personal tier.

**`--mixed` is for a company-owned machine that is also used personally.** It
gets the work tiers and `--vendor` stacks AND the personal tier, which neither
`--work` nor `--personal` can express on its own.

### Per-machine skip list

`PACKAGES_SKIP` holds space-separated brew or cask tokens that one machine
must never get from a shared Brewfile, for example a machine that runs podman
instead of Docker Desktop. The shared files stay untouched: the installer
writes a temp copy of each one without the skipped lines and installs from
that. `brew bundle check` against a shared file will still report a skipped
entry as missing on that machine.

### Vendor stacks

Client environments differ, so vendor-specific software is opt-in and only for
`--work` or `--mixed` machines.
There is one file per PRODUCT FAMILY, not per company, because clients mix
them freely. A client can run Microsoft 365 for mail and AWS for cloud, or
Google for mail and Azure for cloud. Pick one per row that applies:

| What the client uses | Vendor names |
| -------------------- | ------------ |
| Mail, documents, meetings | `m365` (Office, Outlook, Teams, Intune) or `google` (Chrome, Drive; Gmail, Docs and Meet run in the browser) |
| Cloud | `aws`, `azure`, `oci` (any combination) |
| Chat and meetings outside the suite | `slack`, `zoom` |
| Apple documents | `apple` (iWork) |

```bash
# Microsoft 365 mail and Teams, AWS cloud
./packages/install.sh laptop --work --vendor m365 --vendor aws
# Google mail and Meet, AWS and Oracle Cloud, Slack for chat
./packages/install.sh laptop --work --vendor google --vendor aws --vendor oci --vendor slack
```

Each `--vendor NAME` pulls in `Brewfile.apps.work.NAME` (or
`apps.work.NAME.txt` on Linux). Adding a new one means adding a file - no code
change. `--vendor microsoft` was split into `m365` and `azure`; the old name
still installs `m365` and warns. Leave out anything the client's device
management already installed: a cask cannot take over an app it did not
install unless the copy is identical, so it fails and lands in the summary.

Nothing vendor-specific belongs in a shared tier. A personal machine never
receives any of it.

### Interest stacks

A third axis, independent of BOTH role and ownership. Where a vendor stack
answers "which client is this machine for", a stack answers "what does this
machine actually get used for":

```bash
./packages/install.sh workstation --personal --stack finance
```

Each `--stack NAME` pulls in `Brewfile.stack.NAME` (or `stack.NAME.txt` on
Linux, none of which exist yet). Repeatable. Available:

| Stack      | Contents                                                     |
| ---------- | ------------------------------------------------------------ |
| `creative` | Affinity, Krita, Rogue Amoeba audio, ArtCraft apps, FreeCAD, GarageBand, iMovie |
| `finance`  | TradingView, thinkorswim, beancount, fava                    |
| `localai`  | Ollama, LM Studio, Msty Studio, Trae, Block Goose             |
| `mail`     | Canary Mail                                                  |

**Why this axis exists.** These clusters used to live inside the shared
`*.workstation` files, which made them a function of screen size. They are not.
A workstation that wants Docker and BetterDisplay but not Affinity and Ollama
had no flag combination that expressed it - `--workstation` was all-or-nothing
on a `Brewfile.apps.workstation` that mixed window managers, cloud sync,
a creative suite and trading software into one file.

Local AI is the clearest case: it is a poor fit for an Intel Mac (no
Metal-class GPU, so inference is CPU-only), and that has nothing to do with
whether the machine sits on a desk.

Adding a stack means adding a file - no code change. Existing machines keep
whatever they already installed: `brew bundle` never uninstalls, so the carve-up
only changes what a FUTURE run installs. Pass the stacks you want on the next
run to keep them arriving.

## Install resilience

`brew bundle` pre-fetches every download in a file **before** installing any of
it, so one dead upstream URL aborts the whole file having installed nothing -
while printing a green `✔︎` for each download that did succeed. Those
checkmarks are downloads, not installs.

`packages/install.sh` therefore retries a failed file **entry by entry**, so a
single broken package costs exactly itself instead of the other 36 in the file.
Anything still unreachable is listed once at the end of the run.

Never treat a `brew bundle` run as proof of installation. This is the proof:

```bash
for f in packages/macos/Brewfile.*; do
  brew bundle check --file="$f" --verbose 2>&1 | grep -q satisfied \
    || { echo "### $f"; brew bundle check --file="$f" --verbose; }
done
```

## Quick Reference

```bash
# Any OS
./packages/install.sh laptop       # Light machine
./packages/install.sh workstation  # Everything
./packages/install.sh server       # Minimal always-on machine

# Extras
./packages/install.sh --work       # + work apps (tiered by role)
./packages/install.sh --personal   # personal apps (the default unless --work)
./packages/install.sh --stack finance   # + an interest stack (repeatable)
./packages/install.sh --playground # + Testing tools
./packages/install.sh --dry-run    # Preview
./packages/install.sh --cleanup    # Remove unlisted packages (macOS)
```

## Brewfile Structure

| File                      | What's in it                            | Installed for      |
| ------------------------- | --------------------------------------- | ------------------ |
| Brewfile.core             | CLI essentials                          | laptop, workstation |
| Brewfile.dev              | Dev essentials (nvim, tmux, git, mise)  | laptop, workstation |
| Brewfile.dev.workstation  | Docker, k8s, languages, debug proxies   | workstation        |
| Brewfile.ai               | codex, mcp-toolbox, Zed | laptop, workstation |
| Brewfile.ai.personal      | Antigravity CLI, goose CLI, Claude and ChatGPT apps | not --work      |
| Brewfile.apps             | Firefox, 1Password, Alfred, Rectangle   | laptop, workstation |
| Brewfile.apps.workstation | Full GUI suite (browsers, cloud, autos) | workstation        |
| Brewfile.font             | Nerd Fonts                              | laptop, workstation |
| Brewfile.devops           | Terraform, AWS, Ansible                 | workstation        |
| Brewfile.server           | Minimal CLI set + Tailscale + AI CLIs   | server             |
| Brewfile.apps.work        | Vendor-neutral work apps                | --work             |
| Brewfile.apps.work.workstation | Heavy work apps (empty for now)    | --work + workstation |
| Brewfile.apps.work.m365   | Office, Outlook, Teams, Intune          | --vendor m365      |
| Brewfile.apps.work.google | Drive, Chrome                           | --vendor google    |
| Brewfile.apps.work.apple  | iWork (Keynote, Numbers, Pages)         | --vendor apple     |
| Brewfile.apps.work.aws    | aws-vault, SSM plugin (AWS CLI: mise)   | --vendor aws       |
| Brewfile.apps.work.azure  | Azure CLI                               | --vendor azure     |
| Brewfile.apps.work.oci    | nothing now: oci-cli comes from mise    | --vendor oci       |
| Brewfile.apps.work.gemini | Antigravity CLI (antigravity-cli)       | --vendor gemini    |
| Brewfile.apps.work.slack  | Slack                                   | --vendor slack     |
| Brewfile.apps.work.zoom   | Zoom                                    | --vendor zoom      |
| Brewfile.apps.personal    | Slack, Zoom, Signal, Obsidian, Tailscale, App Store apps | not --work |
| Brewfile.apps.personal.workstation | (deliberately empty)           | not --work + workstation |
| Brewfile.playground       | Testing/evaluation                      | --playground       |
| Brewfile.stack.containers | Docker Desktop, lazydocker              | --stack containers |
| Brewfile.stack.creative   | Affinity, Krita, Rogue Amoeba, ArtCraft, FreeCAD | --stack creative |
| Brewfile.stack.finance    | TradingView, thinkorswim, beancount     | --stack finance    |
| Brewfile.stack.localai    | Ollama, LM Studio, Msty Studio, Trae    | --stack localai    |
| Brewfile.stack.mail       | Canary Mail                             | --stack mail       |
| manual-install.txt        | Not in brew                             | -                  |

## What's in each Brewfile

### core

CLI essentials: eza, bat, fd, ripgrep, fzf, zoxide, atuin, jq, yq, etc.

### dev / dev.workstation

Essentials: neovim, tmux, sesh, terminals (kitty/ghostty), git tools,
lazygit, gh, mise, python, VS Code. Alacritty is installed alongside these by
`scripts/setup-alacritty.sh` from the upstream GitHub release, because Homebrew
disabled its cask on 2026-09-01 over the Gatekeeper check and upstream will not
notarize; bump the pinned version in that script to upgrade it.
Workstation adds: docker, k8s tools, rust/ruby/lua (Go comes from mise), wireshark, postman,
dbeaver, figma, media tools.

### Python command-line tools and Go come from mise on the Macs

Homebrew builds each Python app on its own `python@3.x` and later removes that
Python, which breaks the app with "bad interpreter" (bean-check and
git-filter-repo broke that way on 2026-12-20). So on every Mac, mise installs
the Python apps from `tag-macos/config/mise/conf.d/python-tools.toml`, each in
its own virtualenv on a Python 3.14 that uv keeps: beancount, beanquery, fava,
git-filter-repo, rich-cli, neovim-remote, ansible, pre-commit, ranger, httpie,
pipenv, yt-dlp, speedtest-cli and oci-cli. The same file brings uv (which builds
those virtualenvs), Deno (yt-dlp's JavaScript runtime) and the AWS CLI, which is
a self-contained build from aqua with no Python of ours. Go comes from
`tag-macos/config/mise/conf.d/go.toml`. Setup installs all of them after rcup
(`scripts/setup-mise-mac-tools.sh`, run by `install.sh` and the vault's
`setup.sh`), on work Macs too. Their Brewfile lines are comments that
name the mise file, and none of them may come back into a Brewfile, or the
Homebrew copy wins on PATH. A formula that is a C program with only a helper
script in Python (nmap and its ndiff) stays in Homebrew. The evening job
`macos/brew-autoupgrade.sh` upgrades these tools and then checks that each one
still starts.

### ai / ai.personal

Every machine: codex, mcp-toolbox and Zed. mise installs opencode, pi and ccs
on non-work machines. Work machines get opencode from `Brewfile.apps.work`, and
the Antigravity CLI (antigravity-cli) is `--vendor gemini`. Every non-work
machine that is not a server adds the Antigravity CLI, goose CLI and the
Claude and ChatGPT desktop apps, and mise adds qwen-code and kimi-code.
Claude Code itself comes from the native installer (`scripts/setup-claude-code.sh`)
on every role, because the old cask left two `claude` binaries on PATH wherever
the native install also existed.
The heavy AI tier is `--stack localai`, not a role tier.

### apps / apps.workstation

Every machine: Firefox, 1Password and its CLI, Alfred, Rectangle.
Every non-work machine adds (apps.personal): Zen, Slack, Zoom, Signal,
Obsidian, AlDente, Stats, Shottr, goku, SoundSource, Bitwarden, Ente Auth,
Tailscale, and the App Store apps (Amphetamine, Dropover, PastePal).
Workstation adds: Chrome, Comet, Discord, Notion, cloud sync clients,
automation utilities (BTT, Hazel, Keyboard Maestro), HandBrake, yt-dlp, Xcode.
The creative suite and the trading/accounting tools moved out to
`--stack creative` and `--stack finance`.

### server

One self-contained list: shell/CLI parity (eza, bat, fzf, zoxide, atuin,
starship), neovim, tmux + sesh + mosh, gh + lazygit, opencode + kimi-code,
Tailscale. Claude Code comes from the native installer, as on every role.
No other GUI apps. See also `macos/server-setup.sh` for enabling
SSH and always-on power settings.

### font

Nerd Fonts: Fira Code, JetBrains Mono, Iosevka, Meslo, Monaspace, etc.

### devops

Terraform, AWS CLI, Ansible, Packer, etc. Workstation only. Tailscale ships
as a cask in Brewfile.apps.personal/Brewfile.server instead. An Azure client
gets its CLI from `--vendor azure`.

### Tailscale CLI wrapper on macOS

The `tailscale-app` cask puts the CLI inside `Tailscale.app`, not on PATH. A symlink to
the binary inside the bundle crashes with an unknown bundle-identifier error when run.
So `packages/install.sh` writes `~/.local/bin/tailscale` as a two-line wrapper script
(`#!/bin/sh`, then `exec` of the full bundle path with `"$@"`). It replaces an old
symlink made by the installer and refreshes its own wrapper; any other file or symlink
at that path, or a `tailscale` command already on PATH elsewhere, is left alone. A
failure to write the wrapper only warns (`tailscale wrapper incomplete`) and does not
stop the rest of `packages/install.sh`.

### playground

Tools under evaluation. Uncomment to test, then decide to keep or remove.

## Linux

Arch package lists mirror the Brewfile naming and the same role logic
(`*.workstation.txt` tiers install only for the workstation role):

- `packages/arch/core.txt` - CLI essentials
- `packages/arch/dev.txt` / `dev.workstation.txt`
- `packages/arch/ai.txt` / `ai.workstation.txt`
- `packages/arch/apps.txt` / `apps.workstation.txt`
- `packages/arch/devops.txt` / `devops.workstation.txt`
- `packages/arch/apps.work.txt` / `apps.personal.txt`
- `packages/arch/shell.txt` - Shell enhancements
- `packages/arch/font.txt` - Nerd Fonts
- `packages/arch/server.txt` - Minimal server

LM Studio is the exception: workstations get the AppImage via
`scripts/install-lmstudio-appimage.sh`, not a package. See `docs/arch.md`.

Debian uses simpler lists:

- `packages/debian/desktop.txt`
- `packages/debian/server.txt`

## Cleanup

Remove packages not in any Brewfile (macOS only):

```bash
./packages/install.sh --cleanup --dry-run  # Preview
./packages/install.sh --cleanup            # Do it
```
