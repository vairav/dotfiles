#!/usr/bin/env bash
# Test the rcm configuration step of install.sh: a regular ~/.rcrc.local is the
# user's own file and must survive a re-run, while a symlinked one is still
# replaced rather than written through.
# A copy of the installer with its entry point removed runs in a temporary home
# against a fake hostname. Nothing is installed, linked or downloaded.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
echo "work=$work"
mkdir -p "$work/bin" "$work/home"
export work

cat >"$work/bin/hostname" <<'EOF'
#!/bin/bash
echo "hostname $*" >>"$work/calls"
[[ ${1:-} == -s ]] || { echo "fake hostname: unexpected arguments" >&2; exit 3; }
echo test-desk
EOF
chmod +x "$work/bin/hostname"
export PATH="$work/bin:$PATH"

sed '/^main "\$@"/d' "$root/install.sh" >"$work/installer"
cat >>"$work/installer" <<'EOF'
setup_rcrc_local
EOF

fail=0
check() { if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

# What a first run generates. The tags depend on the OS this test runs on, so
# every later expectation is read from here.
mkdir -p "$work/fresh"
HOME="$work/fresh" bash "$work/installer" --laptop --personal >"$work/fresh.log" 2>&1
generated="$work/fresh/.rcrc.local"
mkdir -p "$work/fresh-server"
HOME="$work/fresh-server" bash "$work/installer" --server >"$work/fresh-server.log" 2>&1
server_tags=$(sed -n 's/^TAGS="\(.*\)"$/\1/p' "$work/fresh-server/.rcrc.local" 2>/dev/null |
  tail -1)
expected_tags=$(sed -n 's/^TAGS="\(.*\)"$/\1/p' "$generated" 2>/dev/null | tail -1)
t=0
[[ -f $generated && -n $expected_tags && -n $server_tags && $expected_tags != "$server_tags" ]] &&
  grep -qx 'HOSTNAME="test-desk"' "$generated" && t=1
check "a first run writes the generated file (tags=$expected_tags, server=$server_tags)" "$t"

# The generated file carries a timestamp, so compare everything but that line.
same_generated() {
  diff <(grep -v '^# Generated' "$1") <(grep -v '^# Generated' "$2") >/dev/null
}

custom="# my own rcm settings
DOTFILES_DIRS=\"\$HOME/workspace/dotfiles \$HOME/workspace/second-dotfiles\"
TAGS=\"$expected_tags\"
EXCLUDES=\"extra/thing\"
"

# 1. A regular ~/.rcrc.local survives, byte for byte.
HOME="$work/keep"
mkdir -p "$HOME"
printf '%s' "$custom" >"$HOME/.rcrc.local"
before=$(cksum "$HOME/.rcrc.local")
bash "$work/installer" --laptop --personal >"$work/keep.log" 2>&1; rc=$?
after=$(cksum "$HOME/.rcrc.local")
t=0
[[ $rc == 0 && $before == "$after" ]] &&
  grep -q 'second-dotfiles' "$HOME/.rcrc.local" &&
  grep -q 'extra/thing' "$HOME/.rcrc.local" &&
  grep -q 'Keeping the existing' "$work/keep.log" && t=1
check "a re-run keeps the user's own rcrc.local (rc=$rc)" "$t"

# 2. A different profile is reported, not silently dropped into the file.
HOME="$work/differ"
mkdir -p "$HOME"
printf '%s' "$custom" >"$HOME/.rcrc.local"
bash "$work/installer" --server >"$work/differ.log" 2>&1; rc=$?
t=0
[[ $rc == 0 ]] && grep -q "would have set TAGS=\"$server_tags\"" "$work/differ.log" &&
  [[ $(cat "$HOME/.rcrc.local") == "$(printf '%s' "$custom")" ]] && t=1
check "a changed profile warns instead of overwriting (rc=$rc)" "$t"

# 3. A symlink is replaced, and its target is not written through.
HOME="$work/link"
mkdir -p "$HOME" "$work/overlay"
printf 'overlay copy\n' >"$work/overlay/rcrc.local"
ln -s "$work/overlay/rcrc.local" "$HOME/.rcrc.local"
bash "$work/installer" --laptop --personal >"$work/link.log" 2>&1; rc=$?
t=0
[[ $rc == 0 && -f "$HOME/.rcrc.local" && ! -L "$HOME/.rcrc.local" ]] &&
  same_generated "$HOME/.rcrc.local" "$generated" &&
  [[ $(cat "$work/overlay/rcrc.local") == "overlay copy" ]] && t=1
check "a symlinked rcrc.local is replaced, its target untouched (rc=$rc)" "$t"

# 4. The ml4w excludes must be added to the base list, not replace it. rcrc
# sets EXCLUDES and then sources ~/.rcrc.local, so an assignment there drops
# every base exclusion. Read the result the way rcm does.
excludes_after() { # home -> the list rcrc ends with, home path normalized away
  HOME="$1" bash -c '. "$root/rcrc" >/dev/null 2>&1; printf "%s\n" "$EXCLUDES"' |
    sed "s#$1#HOME#g"
}
export root

HOME="$work/ml4w"; mkdir -p "$HOME"
bash "$work/installer" --laptop --ml4w >"$work/ml4w.log" 2>&1; rc=$?
list=$(excludes_after "$HOME")
t=0
[[ $rc == 0 && $list == *config/kitty* && $list == *" docs "* && $list == *" packages "* &&
   $list == *" hooks "* && $list == *"README.md"* ]] && t=1
check "ml4w keeps the base exclusions and adds its own (rc=$rc)" "$t"

HOME="$work/noml4w"; mkdir -p "$HOME"
bash "$work/installer" --laptop >"$work/noml4w.log" 2>&1; rc=$?
base=$(excludes_after "$work/fresh")
list=$(excludes_after "$HOME")
t=0
[[ $rc == 0 && -n $base && $list == "$base" ]] &&
  ! grep -q '^EXCLUDES=' "$HOME/.rcrc.local" && t=1
check "without ml4w the exclusion list stays the base one (rc=$rc)" "$t"

# 5. The generated line must survive a shell that has no EXCLUDES yet.
HOME="$work/ml4w" bash -c 'set -u; . "$HOME/.rcrc.local"' >"$work/unset.log" 2>&1; rc=$?
t=0; [[ $rc == 0 ]] && t=1
check "the generated excludes line works with no EXCLUDES set (rc=$rc)" "$t"

# 6. A file left by an older --ml4w run assigned EXCLUDES and dropped the base
# list. That exact line must be rewritten to append, once and idempotently.
HOME="$work/old-ml4w"; mkdir -p "$HOME"
printf 'TAGS="%s"\nEXCLUDES="config/kitty config/hypr"\n' "$expected_tags" >"$HOME/.rcrc.local"
bash "$work/installer" --laptop --ml4w >"$work/old-ml4w.log" 2>&1; rc1=$?
bash "$work/installer" --laptop --ml4w >"$work/old-ml4w2.log" 2>&1; rc2=$?
list=$(excludes_after "$HOME")
t=0
# shellcheck disable=SC2016  # matching a literal shell variable reference
[[ $rc1 == 0 && $rc2 == 0 && $list == *config/kitty* && $list == *config/hypr* &&
   $list == *" docs "* && $list == *" packages "* && $list == *"README.md"* ]] &&
  grep -qxF 'EXCLUDES="${EXCLUDES:-} config/kitty config/hypr"' "$HOME/.rcrc.local" &&
  [[ $(grep -c '^EXCLUDES=' "$HOME/.rcrc.local") == 1 ]] && t=1
check "an old --ml4w EXCLUDES assignment is rewritten to append once (rc=$rc1/$rc2)" "$t"

# 7. A hand-written file with only TAGS (the README manual setup) must gain the
# ml4w exclusions when install.sh --ml4w runs, without losing its TAGS line.
HOME="$work/manual-tags"; mkdir -p "$HOME"
printf 'TAGS="%s"\n' "$expected_tags" >"$HOME/.rcrc.local"
bash "$work/installer" --laptop --ml4w >"$work/manual-tags.log" 2>&1; rc1=$?
bash "$work/installer" --laptop --ml4w >"$work/manual-tags2.log" 2>&1; rc2=$?
list=$(excludes_after "$HOME")
t=0
[[ $rc1 == 0 && $rc2 == 0 && $list == *config/kitty* && $list == *" docs "* &&
   $list == *" packages "* && $(grep -c '^EXCLUDES=' "$HOME/.rcrc.local") == 1 ]] &&
  grep -qx "TAGS=\"$expected_tags\"" "$HOME/.rcrc.local" && t=1
check "--ml4w adds appending excludes to a TAGS-only file once (rc=$rc1/$rc2)" "$t"

# 8. An empty ~/.rcrc.local has nothing to keep and gets the generated settings.
HOME="$work/empty"; mkdir -p "$HOME"
: >"$HOME/.rcrc.local"
bash "$work/installer" --laptop --personal >"$work/empty.log" 2>&1; rc=$?
t=0; [[ $rc == 0 && -s $HOME/.rcrc.local ]] &&
  grep -qx "TAGS=\"$expected_tags\"" "$HOME/.rcrc.local" && t=1
check "an empty rcrc.local is filled in instead of kept empty (rc=$rc)" "$t"

# 9. A HOSTNAME line that names a different machine is flagged by a warning.
HOME="$work/other-host"; mkdir -p "$HOME"
printf 'TAGS="%s"\nHOSTNAME="other-test-host"\n' "$expected_tags" >"$HOME/.rcrc.local"
bash "$work/installer" --laptop --personal >"$work/other-host.log" 2>&1; rc=$?
t=0; [[ $rc == 0 ]] && grep -q 'other-test-host' "$work/other-host.log" &&
  grep -q 'HOSTNAME' "$work/other-host.log" && grep -q 'test-desk' "$work/other-host.log" && t=1
check "a mismatched HOSTNAME in the kept file warns (rc=$rc)" "$t"

echo "work=$work fail=$fail"
exit "$fail"
