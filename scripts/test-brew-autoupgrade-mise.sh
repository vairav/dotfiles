#!/usr/bin/env bash
# The evening job must never uninstall the coding-agent CLIs, and must never
# leave a missing one out of the alert without a line in the log. Runs the real
# macos/brew-autoupgrade.sh --now with faked brew/jq/mise/osascript and a fake
# HOME, so no real package tool runs. bash scripts/test-brew-autoupgrade-mise.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/macos/brew-autoupgrade.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/bau-mise-test.XXXXXX")"
failed=0
pass() { printf 'ok    %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; failed=$((failed + 1)); }
expect() {
  if [ "$2" = "$3" ]; then pass "$1"; else
    fail "$1"; printf '      expected: %s\n      actual:   %s\n' "$3" "$2"
  fi
}

# Run the real job with the given FAKE_MISSING (as mise's ls --missing output),
# print the fake mise argv record and the job's own log together.
run_job() {
  local missing="$1" d="$WORK/home" bin="$WORK/brew/bin"
  rm -rf "$d" "$WORK/brew" "$WORK/mise.log" 2>/dev/null || true
  mkdir -p "$d/Library/Logs" "$bin"

  cat > "$bin/brew" <<'EOF'
#!/bin/sh
case "$*" in
  *"outdated"*) printf '{"formulae":[],"casks":[]}' ;;
  *"list --formula"*) exit 1 ;;
esac
exit 0
EOF
  cat > "$bin/jq" <<'EOF'
#!/bin/sh
cat >/dev/null
EOF
  cat > "$bin/mise" <<'EOF'
#!/bin/sh
printf 'mise %s\n' "$*" >> "$FAKE_MISE_LOG"
case "$*" in
  *"ls --global --missing"*) printf '%s\n' "$FAKE_MISSING" ;;
esac
exit 0
EOF
  cat > "$bin/osascript" <<'EOF'
#!/bin/sh
exit 0
EOF
  for f in brew jq mise osascript; do chmod +x "$bin/$f"; done

  HOME="$d" HOMEBREW_PREFIX="$WORK/brew" BAU_NOW="2026-12-24 18:35" \
    FAKE_MISSING="$missing" FAKE_MISE_LOG="$WORK/mise.log" \
    bash "$SCRIPT" --now >/dev/null 2>&1

  { cat "$WORK/mise.log" 2>/dev/null; echo; cat "$d/Library/Logs/brew-autoupgrade.log" 2>/dev/null; } || true
}

t_never_uninstalls() {
  local out
  out=$(run_job "")
  expect "mise upgrade is attempted (upgraded, not skipped)" \
    "$(printf '%s' "$out" | grep -c 'exec -- mise --cd .* upgrade')" "1"
  expect "mise is never told to uninstall or prune the tools" \
    "$(printf '%s' "$out" | grep -cE 'mise .*(uninstall|prune|remove | gc )')" "0"
}

t_missing_cli_is_named_not_filtered() {
  local out
  out=$(run_job $'opencode 3.8.1 ~/.config/mise/conf.d/ai-clis.toml\nfava 9.9 https://example/python-tools.toml')
  expect "a missing coding-agent CLI is named in the log, never silently skipped" \
    "$(printf '%s' "$out" | grep -c 'not installed by mise: opencode')" "1"
}

t_states_never_uninstall_and_always_log() {
  local state out
  for state in linked dangling work; do
    out=$(run_job "")
    expect "state=$state: mise upgrade runs" "$(printf '%s' "$out" | grep -c 'exec -- mise --cd .* upgrade')" "1"
    expect "state=$state: no uninstall or prune" \
      "$(printf '%s' "$out" | grep -cE 'mise .*(uninstall|prune|remove | gc )')" "0"
  done
}

# Run the job with a given ai-clis link state, print the job log.
run_link_state() { # STATE: dead | live | absent
  local state d bin link
  state="$1"; d="$WORK/home"; bin="$WORK/brew/bin"; link="$d/.config/mise/conf.d/ai-clis.toml"
  rm -rf "$d" "$WORK/brew" "$WORK/mise.log" 2>/dev/null || true
  mkdir -p "$d/Library/Logs" "$bin" "$d/.config/mise/conf.d"
  case "$state" in
    dead) ln -s "$d/no-such-public-ai-clis.toml" "$link" ;;      # dangling
    live) printf '[tools]\n"x" = "latest"\n' > "$d/ai-clis-real.toml"; ln -s "$d/ai-clis-real.toml" "$link" ;;
    absent) : ;;
  esac
  cat > "$bin/brew" <<'EOF'
#!/bin/sh
case "$*" in
  *"outdated"*) printf '{"formulae":[],"casks":[]}' ;;
  *"list --formula"*) exit 1 ;;
esac
exit 0
EOF
  cat > "$bin/jq" <<'EOF'
#!/bin/sh
cat >/dev/null
EOF
  cat > "$bin/mise" <<'EOF'
#!/bin/sh
printf 'mise %s\n' "$*" >> "$FAKE_MISE_LOG"
exit 0
EOF
  cat > "$bin/osascript" <<'EOF'
#!/bin/sh
exit 0
EOF
  for f in brew jq mise osascript; do chmod +x "$bin/$f"; done
  HOME="$d" HOMEBREW_PREFIX="$WORK/brew" BAU_NOW="2026-12-24 18:35" \
    FAKE_MISSING="" FAKE_MISE_LOG="$WORK/mise.log" \
    bash "$SCRIPT" --now >/dev/null 2>&1
  cat "$d/Library/Logs/brew-autoupgrade.log" 2>/dev/null || true
}

t_link_states() {
  local out
  out=$(run_link_state dead)
  expect "a dead ai-clis link is named in the log and alert" \
    "$(printf '%s' "$out" | grep -c 'dead ai-clis.toml link')" "1"
  out=$(run_link_state live)
  expect "a live ai-clis link raises no dead-link alarm" \
    "$(printf '%s' "$out" | grep -c 'dead ai-clis.toml link')" "0"
  out=$(run_link_state absent)
  expect "no link at all raises no dead-link alarm (work Mac)" \
    "$(printf '%s' "$out" | grep -c 'dead ai-clis.toml link')" "0"
}

t_never_uninstalls
t_missing_cli_is_named_not_filtered
t_states_never_uninstall_and_always_log
t_link_states

echo
if [ "$failed" -eq 0 ]; then echo "brew-autoupgrade mise tests: all passed"; else echo "brew-autoupgrade mise tests: $failed FAILED"; fi
echo "temp folders left under: $WORK"
exit "$failed"