#!/usr/bin/env bash
# Test ml4w/patches.sh: the dock patch may only report success when it really
# changed the file, and must not leave a half-written temporary file next to a
# settings file that ml4w's own app reads.
# Fakes only: a temporary home with fixture JSON. Real jq, no ml4w, no rcup.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
script="$root/ml4w/patches.sh"
work=$(mktemp -d)
echo "work=$work"
export HOME="$work/home"
settings="$HOME/.config/ml4w/settings"
dock="$settings/dock.json"
waybar="$HOME/.config/waybar/modules.json"

# The waybar patch uses GNU `sed -i`, which macOS does not ship. Put gsed in
# front of the script's PATH when it is available, and skip that one case when
# it is not: the script under test is Arch-only code.
mkdir -p "$work/bin"
GSED=$(command -v gsed 2>/dev/null || true)
if [[ -z $GSED ]] && sed --version >/dev/null 2>&1; then GSED=$(command -v sed); fi
if [[ -n $GSED ]]; then
  printf '#!/bin/bash\nexec "%s" "$@"\n' "$GSED" >"$work/bin/sed"
  chmod +x "$work/bin/sed"
fi
RUNPATH="$work/bin:$PATH"
BASH_BIN=$(command -v bash)
# An empty PATH, to see the script's own "no jq" branch: macOS ships /usr/bin/jq.
mkdir -p "$work/nojq-bin"

fail=0
skipped=0
check() { if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

new_fixture() { # new_fixture <dock contents or NONE> [waybar]
  rm -f "$dock" "$waybar" "$settings"/dock-autohide "$settings"/dock.json.* 2>/dev/null
  mkdir -p "$settings" "$HOME/.config/waybar"
  chmod 755 "$settings"
  [[ $1 == NONE ]] || printf '%s' "$1" >"$dock"
  if [[ ${2:-} == waybar ]]; then
    # Three lines from the match on: the patch reads two lines past it.
    cat >"$waybar" <<'JSON'
{
  "modules": {
    "wlr/workspaces": {
      "persistent-workspaces": {"1": 1, "2": 2},
      "all-outputs": true
    }
  }
}
JSON
  fi
  return 0
}
leftovers() {
  local f n=0
  for f in "$settings"/dock.json.*; do [[ -e $f ]] && n=$((n + 1)); done
  echo "$n"
}

# 1. A normal file gets the setting.
new_fixture '{"dock":{"autohide":false,"pinned":["a"]}}'
PATH="$RUNPATH" "$BASH_BIN" "$script" >"$work/ok.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && $(jq -r '.dock.autohide' "$dock") == true &&
   $(jq -r '.dock.pinned[0]' "$dock") == a && $(leftovers) == 0 ]] &&
  grep -q 'set dock.autohide = true' "$work/ok.out" && t=1
check "a valid file is patched and keeps its other keys (rc=$rc)" "$t"

# 2. Already patched: no rewrite, no temp file.
new_fixture '{"dock":{"autohide":true}}'
before=$(cksum "$dock")
PATH="$RUNPATH" "$BASH_BIN" "$script" >"$work/already.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && $(cksum "$dock") == "$before" && $(leftovers) == 0 ]] &&
  grep -q 'autohide already true' "$work/already.out" && t=1
check "an already patched file is left alone (rc=$rc)" "$t"

# 3. Invalid JSON: no success claim, no leftover, the file untouched.
new_fixture '{"dock": {"autohide": fal'
before=$(cksum "$dock")
PATH="$RUNPATH" "$BASH_BIN" "$script" >"$work/bad.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && $(cksum "$dock") == "$before" && $(leftovers) == 0 ]] &&
  grep -q 'did not apply' "$work/bad.out" &&
  ! grep -q 'set dock.autohide = true' "$work/bad.out" && t=1
check "invalid JSON warns instead of claiming success (rc=$rc)" "$t"

# 4. A settings folder that cannot hold a temporary file.
new_fixture '{"dock":{"autohide":false}}'
before=$(cksum "$dock")
chmod 500 "$settings"
PATH="$RUNPATH" "$BASH_BIN" "$script" >"$work/ro.out" 2>&1; rc=$?
chmod 755 "$settings"
t=0
[[ $(cksum "$dock") == "$before" && $(leftovers) == 0 ]] &&
  grep -q 'did not apply' "$work/ro.out" &&
  ! grep -q 'set dock.autohide = true' "$work/ro.out" && t=1
check "an unwritable settings folder warns instead of claiming success (rc=$rc)" "$t"

# 5. No jq at all: the existing warning, and no claim.
new_fixture '{"dock":{"autohide":false}}'
PATH="$work/nojq-bin" "$BASH_BIN" "$script" >"$work/nojq.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && $(leftovers) == 0 ]] && grep -q 'jq not found' "$work/nojq.out" &&
  ! grep -q 'set dock.autohide = true' "$work/nojq.out" && t=1
check "a missing jq warns and changes nothing (rc=$rc)" "$t"

# 6. No dock.json: the older nwg-dock flag file, as before.
new_fixture NONE
PATH="$RUNPATH" "$BASH_BIN" "$script" >"$work/nodock.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && -f "$settings/dock-autohide" ]] &&
  grep -q 'created dock-autohide flag' "$work/nodock.out" && t=1
check "without dock.json the flag file is still created (rc=$rc)" "$t"

# 7. The waybar patch still applies, and a machine without ml4w is skipped.
if [[ -n $GSED ]]; then
  new_fixture '{"dock":{"autohide":true}}' waybar
  PATH="$RUNPATH" "$BASH_BIN" "$script" >"$work/waybar.out" 2>&1; rc=$?
  t=0
  [[ $rc == 0 ]] && grep -q '"persistent-workspaces": {}' "$waybar" &&
    grep -q '"all-outputs": false' "$waybar" &&
    grep -q 'workspace patches applied' "$work/waybar.out" && t=1
  check "the waybar patch still applies (rc=$rc)" "$t"
else
  echo "SKIP the waybar patch still applies (no GNU sed here)"
  skipped=1
fi

mv "$HOME/.config/ml4w" "$work/ml4w-moved"
PATH="$RUNPATH" "$BASH_BIN" "$script" >"$work/noml4w.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && ! -s "$work/noml4w.out" ]] && t=1
check "a machine without ml4w is skipped silently (rc=$rc)" "$t"

# 8. An empty dock.json is not patched: jq outputs nothing and must fail -e.
new_fixture ''
PATH="$RUNPATH" "$BASH_BIN" "$script" >"$work/empty.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && ! -s $dock && $(leftovers) == 0 ]] &&
  grep -q 'did not apply' "$work/empty.out" &&
  ! grep -q 'set dock.autohide = true' "$work/empty.out" && t=1
check "an empty dock.json warns instead of claiming success (rc=$rc)" "$t"

echo "work=$work fail=$fail skipped=$skipped"
exit "$fail"
