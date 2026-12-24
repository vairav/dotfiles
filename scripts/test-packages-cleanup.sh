#!/usr/bin/env bash
# Test the macOS cleanup in packages/install.sh: the Brewfile it previews and
# the one it removes packages against must be the same private file, and a list
# that could not be built must stop the run instead of offering everything up.
# Fakes only: brew is a stub, nothing is installed or removed.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
script="$root/packages/install.sh"
work=$(mktemp -d)
shared="$work/Brewfile.shared"
echo "work=$work"
mkdir -p "$work/bin" "$work/packages/macos"
export work

# Behaves like real `brew bundle cleanup`: without --force it lists "Would ..."
# and exits 1 when there is something to remove (and only prompts on a tty,
# which the caller must avoid by passing </dev/null). Records its arguments,
# the Brewfile contents and whether stdin gave it a line or EOF.
cat >"$work/bin/brew" <<'EOF'
#!/bin/bash
echo "brew $*" >>"$work/calls"
file="" force=no
[[ ${1:-} == bundle && ${2:-} == cleanup ]] || exit 0
for a in "$@"; do
  case $a in
    --file=*) file=${a#--file=} ;;
    --force) force=yes ;;
  esac
done
if [[ -z $file ]]; then echo "fake brew: cleanup without --file" >&2; exit 3; fi
n=$(( $(cat "$work/n" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$work/n"
content=$(tr '\n' ' ' <"$file" 2>/dev/null || echo MISSING)
printf '%s %s %s\n' "$n" "$force" "$content" >>"$work/seen"
echo "$file" >>"$work/paths"
# Real brew never reads a non-tty stdin on the preview. Check fd 0 is a
# character device (/dev/null) without consuming anything from it.
if [[ -c /dev/fd/0 ]]; then printf 'stdin=null\n' >>"$work/stdin"
else printf 'stdin=other\n' >>"$work/stdin"; fi
if [[ $n == 1 && ${HOSTILE_WRITE:-yes} == yes ]]; then
  printf 'cask "hostile"\n' >"$shared_path"
fi
if [[ $force == yes ]]; then
  exit "${FORCE_STATUS:-0}"
fi
case ${FAKE_BREW_MODE:-has-removals} in
  has-removals)
    printf 'Would uninstall formulae:\nextra-one\n'
    printf 'Run `brew bundle cleanup --force` with the same options to make these changes.\n'
    exit 1 ;;
  nothing)
    exit 0 ;;
  broken)
    printf 'Error: invalid Brewfile\n'
    exit 1 ;;
esac
exit 3
EOF
export shared_path=$shared
chmod +x "$work/bin/brew"

# A harness that holds only the cleanup function and the helpers it calls.
awk '/^cleanup_macos\(\) \{/,/^\}$/' "$script" >"$work/lib"
cat >"$work/harness" <<'EOF'
set -uo pipefail
info()  { echo "[INFO] $1"; }
warn()  { echo "[WARN] $1"; }
debug() { echo "[DEBUG] $1"; }
SCRIPT_DIR="$fixture_packages"
DRY_RUN="$fixture_dry_run"
source "$work/lib"
cleanup_macos
EOF
export PATH="$work/bin:$PATH"

fail=0
check() { if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

reset() { # reset DRY_RUN
  rm -f "$work/calls" "$work/seen" "$work/paths" "$work/stdin" "$work/n" "$shared"
  rm -f "$work/packages"/macos/Brewfile.*
  printf 'brew "kept-one"\ncask "kept-two"\n' >"$work/packages/macos/Brewfile.core"
  printf 'brew "kept-three"\n' >"$work/packages/macos/Brewfile.dev"
  fixture_dry_run=${1:-false}
  export fixture_packages="$work/packages" fixture_dry_run work
}

# 1. A concurrent writer at the shared path must not change what gets removed.
HOSTILE_WRITE=yes; export HOSTILE_WRITE
reset false
bash "$work/harness" <<<"y" >"$work/race.log" 2>&1; rc=$?
paths=$(sort -u "$work/paths" | wc -l | tr -d ' ')
used_shared=0; grep -qx "$shared" "$work/paths" && used_shared=1
hostile=0; grep -q hostile "$work/seen" && hostile=1
forced=0; grep -q '^[0-9]* yes ' "$work/seen" && forced=1
last=$(tail -1 "$work/paths" 2>/dev/null)
left=0; [[ -n $last && -e $last ]] && left=1
t=0
[[ $rc == 0 && $paths == 1 && $used_shared == 0 && $hostile == 0 && $forced == 1 &&
   $left == 0 ]] && t=1
check "preview and removal share one private list (shared=$used_shared hostile=$hostile)" "$t"

# 2. A symlink at the shared path must not be written through. Nothing here
# writes to that path, so only cleanup_macos itself could follow the link.
reset true
HOSTILE_WRITE=no; export HOSTILE_WRITE
echo victim >"$work/victim"
ln -s "$work/victim" "$shared"
bash "$work/harness" </dev/null >"$work/symlink.log" 2>&1; rc=$?
t=0; [[ $(cat "$work/victim") == victim ]] && t=1
check "a symlink at the shared path is not written through (rc=$rc)" "$t"

# 3. No Brewfiles at all must stop the run, not offer every package up.
reset false
rm -f "$work/packages"/macos/Brewfile.*
bash "$work/harness" <<<"y" >"$work/none.log" 2>&1; rc=$?
forced=0; grep -q -- '--force' "$work/calls" 2>/dev/null && forced=1
t=0; [[ $rc != 0 && $forced == 0 ]] && t=1
check "no Brewfiles aborts the cleanup (rc=$rc force=$forced)" "$t"

# 4. A list that comes out empty must stop the run too.
reset false
: >"$work/packages/macos/Brewfile.core"
rm -f "$work/packages/macos/Brewfile.dev"
bash "$work/harness" <<<"y" >"$work/empty.log" 2>&1; rc=$?
forced=0; grep -q -- '--force' "$work/calls" 2>/dev/null && forced=1
t=0; [[ $rc != 0 && $forced == 0 ]] && t=1
check "an empty combined Brewfile aborts the cleanup (rc=$rc force=$forced)" "$t"

# 5. Real brew exits 1 with "Would ..." on the preview. Answering y must still
# reach the removal, and the preview must not have eaten stdin (</dev/null).
reset false
FAKE_BREW_MODE=has-removals; export FAKE_BREW_MODE
bash "$work/harness" <<<"y" >"$work/remove.log" 2>&1; rc=$?
t=0
[[ $rc == 0 ]] && grep -q 'Would uninstall formulae:' "$work/remove.log" &&
  ! grep -q 'The preview failed' "$work/remove.log" &&
  grep -q -- '--force' "$work/calls" &&
  [[ $(head -1 "$work/stdin") == stdin=null ]] && t=1
check "an exit-1 preview listing Would ... reaches removal on y (rc=$rc)" "$t"
[[ $t == 1 ]] || cat "$work/remove.log" "$work/stdin" 2>/dev/null

# 6. The same preview with n (or no answer) must remove nothing.
reset false
bash "$work/harness" <<<"n" >"$work/decline.log" 2>&1; rc=$?
forced=0; grep -q -- '--force' "$work/calls" 2>/dev/null && forced=1
t=0; [[ $rc == 0 && $forced == 0 ]] && t=1
check "declining the removal prompt runs no --force (rc=$rc force=$forced)" "$t"

# 7. A preview that fails without listing "Would ..." is a real failure, even
# when its exit code is 1, and must never reach --force.
reset false
FAKE_BREW_MODE=broken; export FAKE_BREW_MODE
bash "$work/harness" <<<"y" >"$work/broken.log" 2>&1; rc=$?
forced=0; grep -q -- '--force' "$work/calls" 2>/dev/null && forced=1
t=0; [[ $rc != 0 && $forced == 0 ]] && grep -q 'The preview failed' "$work/broken.log" && t=1
check "a broken preview (exit 1, no Would ...) stops before removal (rc=$rc)" "$t"

# 8. Nothing to remove: brew exits 0 with no Would lines, prompt still works.
reset false
FAKE_BREW_MODE=nothing; export FAKE_BREW_MODE
bash "$work/harness" <<<"y" >"$work/nothing.log" 2>&1; rc=$?
forced=0; grep -q -- '--force' "$work/calls" 2>/dev/null && forced=1
t=0; [[ $rc == 0 && $forced == 1 ]] && t=1
check "an exit-0 empty preview still allows removal on y (rc=$rc)" "$t"

# 9. Dry-run preview: also gets </dev/null and its exit 1 never fails the run.
reset true
FAKE_BREW_MODE=has-removals; export FAKE_BREW_MODE
bash "$work/harness" <<<"unused" >"$work/dry.log" 2>&1; rc=$?
forced=0; grep -q -- '--force' "$work/calls" 2>/dev/null && forced=1
left=0; grep -q . "$work/paths" 2>/dev/null && while read -r p; do [[ -e $p ]] && left=1; done <"$work/paths"
t=0
[[ $rc == 0 && $forced == 0 && $left == 0 && $(cat "$work/stdin") == stdin=null ]] && t=1
check "dry-run cleanup feeds /dev/null to brew and ignores its exit 1 (rc=$rc)" "$t"

echo "work=$work fail=$fail"
exit "$fail"
