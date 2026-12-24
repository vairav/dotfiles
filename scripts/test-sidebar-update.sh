#!/usr/bin/env bash
# Test tmux/agent-sidebar/sidebar-update.sh: one update at a time, so a second
# run cannot delete the release directory the first one just made current.
# Fakes only: git, cargo and rm are stubs in a temporary folder. No network, no
# real build, and no recursive delete anywhere in this test.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
script="$root/tmux/agent-sidebar/sidebar-update.sh"
work=$(mktemp -d)
echo "work=$work"
export HOME="$work/home"
mkdir -p "$work/bin" "$HOME/Library/Logs" "$HOME/.local/bin"
export ROOT="$work/root" SRC="$work/root/src" LOG="$HOME/Library/Logs/sidebar-update.log"
export SIDEBAR_ROOT="$ROOT" SIDEBAR_NO_FILE=1
export SIDEBAR_PATCH="$root/tmux/agent-sidebar/local-no-network.patch"
export SIDEBAR_BIN_LINK="$HOME/.local/bin/tmux-agent-sidebar"
mkdir -p "$SRC/.git" "$ROOT/releases" "$work/grave"

# The script pins its own PATH, so the fakes go in front of it. Everything else
# about the file under test is untouched.
sed "s#^export PATH=#export PATH=\"$work/bin:\"#" "$script" >"$work/script"
chmod +x "$work/script"

cat >"$work/bin/git" <<'EOF'
#!/bin/bash
echo "git $*" >>"$work/$RUN_NAME.calls"
if [[ ${1:-} == clone ]]; then mkdir -p "${3:?}/.git"; exit 0; fi
[[ ${1:-} == -C && -n ${2:-} ]] || { echo "fake git: expected -C REPO" >&2; exit 3; }
repo=$2; shift 2
case ${1:-} in
  fetch)
    [[ $repo == "$SRC" ]] || { echo "fake git: fetch outside the source clone" >&2; exit 3; }
    exit "${FETCH_STATUS:-0}" ;;
  tag) [[ $repo == "$SRC" ]] || exit 3; printf '%s\n' "${TAGS:-v2.0.0}"; exit 0 ;;
  worktree)
    case ${2:-} in
      prune|remove) exit 0 ;;
      add) dir=${5:?}
        [[ $dir == "$ROOT/releases/"* ]] || {
          echo "fake git: worktree outside releases" >&2; exit 3; }
        [[ ${WORKTREE_STATUS:-0} == 0 ]] || {
          echo "fake git: worktree add failed (disk full)" >&2; exit "$WORKTREE_STATUS"; }
        mkdir -p "$dir/src"
        printf '[package]\nname = "tmux-agent-sidebar"\nversion = "2.0.0"\n' >"$dir/Cargo.toml"
        exit 0 ;;
      *) echo "fake git: unexpected worktree call" >&2; exit 3 ;;
    esac ;;
  apply) [[ ${2:-} == --3way && ${3:-} == "$SIDEBAR_PATCH" ]] || {
          echo "fake git: unexpected apply" >&2; exit 3; }
    [[ ${APPLY_STATUS:-0} == 0 ]] || exit "$APPLY_STATUS"
    echo '// Local build: no release check' >"$repo/src/version.rs"
    echo '// Local build: no gh pr view' >"$repo/src/git.rs"
    exit 0 ;;
esac
echo "fake git: unexpected call" >&2
exit 3
EOF
cat >"$work/bin/cargo" <<'EOF'
#!/bin/bash
echo "cargo $*" >>"$work/$RUN_NAME.calls"
[[ ${1:-} == build && ${2:-} == --release && ${3:-} == --locked && ${4:-} == --quiet ]] || {
  echo "fake cargo: unexpected arguments" >&2; exit 3; }
if [[ ${SIDEBAR_TEST_HOLD:-} == 1 ]]; then
  : >"$work/A-in-build"
  for _ in $(seq 1 400); do [[ -f "$work/B-exited" ]] && break; sleep 0.05; done
fi
[[ ${CARGO_STATUS:-0} == 0 ]] || exit "$CARGO_STATUS"
mkdir -p target/release
printf '#!/bin/bash\necho "tmux-agent-sidebar 2.0.0"\n' >target/release/tmux-agent-sidebar
chmod +x target/release/tmux-agent-sidebar
EOF
# Records every removal and moves release directories aside instead of deleting
# them, so this test never runs a recursive delete of its own.
cat >"$work/bin/rm" <<'EOF'
#!/bin/bash
echo "rm $*" >>"$work/$RUN_NAME.calls"
for a in "$@"; do
  case $a in -*) continue ;; esac
  case $a in
    "$ROOT/releases/"*)
      [[ -e $a ]] || continue
      if [[ -d $a && ! -L $a ]]; then
        mv "$a" "$work/grave/$(basename "$a").$$"   # never a recursive delete here
      else
        "$REAL_RM" -f -- "$a"
      fi ;;
    *) echo "fake rm: refusing to remove $a" >&2; exit 3 ;;
  esac
done
EOF
cat >"$work/bin/mv" <<'EOF'
#!/bin/bash
for last in "$@"; do :; done
if [[ ${SWITCH_FAIL:-0} == 1 && $last == "$ROOT/current" ]]; then
  echo "fake mv: could not switch the current link" >&2
  exit 1
fi
exec "$REAL_MV" "$@"
EOF
chmod +x "$work/bin/"*
REAL_RM=$(command -v rm)      # the fake rm is on the script's PATH, not `command`
REAL_MV=$(command -v mv)
export work ROOT SRC REAL_RM REAL_MV

fail=0
check() { if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

generation=0
# A fresh fixture by moving the old one aside: this test never deletes a tree.
reset() { # reset [tag-current]
  rm -f "$work"/A.calls "$work"/B.calls "$work/A-in-build" "$work/B-exited"
  generation=$((generation + 1))
  [[ -d $ROOT ]] && mv "$ROOT" "$work/grave/root.$generation"
  mkdir -p "$SRC/.git" "$ROOT/releases"
  if [[ -n ${1:-} ]]; then
    mkdir -p "$ROOT/releases/$1/target/release"
    printf '#!/bin/bash\necho old\n' >"$ROOT/releases/$1/target/release/tmux-agent-sidebar"
    chmod +x "$ROOT/releases/$1/target/release/tmux-agent-sidebar"
    ln -sfn "$ROOT/releases/$1" "$ROOT/current"
  fi
  return 0
}
logged() { grep -q -e "$2" "$work/$1.calls" 2>/dev/null; }

# 1. A run that finds the lock held does nothing at all.
reset v1.0.0
mkdir -p "$ROOT/update.lock"
RUN_NAME=B bash "$work/script" --now >"$work/locked.out" 2>&1; rc=$?
t=0
[[ $rc != 0 && -d "$ROOT/releases/v1.0.0" ]] && ! logged B '^rm ' &&
  ! logged B 'worktree add' && ! logged B '^cargo ' &&
  [[ $(readlink "$ROOT/current") == "$ROOT/releases/v1.0.0" ]] && t=1
check "a held lock stops the second run before it removes anything (rc=$rc)" "$t"

# 2. Two real runs at once: the second must not delete the first one's build.
reset v1.0.0
RUN_NAME=A SIDEBAR_TEST_HOLD=1 bash "$work/script" --now >"$work/A.out" 2>&1 &
apid=$!
for _ in $(seq 1 200); do [[ -f "$work/A-in-build" ]] && break; sleep 0.05; done
RUN_NAME=B bash "$work/script" --now >"$work/B.out" 2>&1; brc=$?
: >"$work/B-exited"
wait "$apid"; arc=$?
t=0
[[ $arc == 0 && $brc != 0 && -d "$ROOT/releases/v2.0.0" ]] && ! logged B '^rm ' &&
  [[ $(readlink "$ROOT/current") == "$ROOT/releases/v2.0.0" &&
     -x "$ROOT/current/target/release/tmux-agent-sidebar" ]] && t=1
check "a concurrent run leaves the promoted build in place (A=$arc B=$brc)" "$t"

# 3. A failed update must not leave the lock behind.
reset v1.0.0
RUN_NAME=A CARGO_STATUS=1 bash "$work/script" --now >"$work/build-fail.out" 2>&1; rc=$?
t=0
[[ $rc != 0 && ! -e "$ROOT/update.lock" ]] &&
  [[ $(readlink "$ROOT/current") == "$ROOT/releases/v1.0.0" ]] && t=1
check "a failed build releases the lock and keeps the old build (rc=$rc)" "$t"

# 4. A lock left by a killed run must not block the next one for good.
reset v1.0.0
mkdir -p "$ROOT/update.lock"
touch -t 202001010000 "$ROOT/update.lock"
RUN_NAME=A bash "$work/script" --now >"$work/stale.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && ! -e "$ROOT/update.lock" ]] &&
  [[ $(readlink "$ROOT/current") == "$ROOT/releases/v2.0.0" ]] && t=1
check "a lock older than an hour is broken and the update runs (rc=$rc)" "$t"

# 5. A normal run still works, and cleans up after itself.
reset
RUN_NAME=A bash "$work/script" --now >"$work/normal.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && ! -e "$ROOT/update.lock" && -L "$SIDEBAR_BIN_LINK" ]] &&
  [[ $(readlink "$ROOT/current") == "$ROOT/releases/v2.0.0" ]] && t=1
check "a normal run installs and leaves no lock (rc=$rc)" "$t"

# 6. A failed tag fetch must not be reported as up to date, or acted on.
reset v2.0.0
RUN_NAME=A FETCH_STATUS=1 bash "$work/script" --now >"$work/fetch-now.out" 2>&1; rc=$?
t=0
[[ $rc != 0 && $(readlink "$ROOT/current") == "$ROOT/releases/v2.0.0" ]] &&
  ! logged A '^rm ' && ! logged A 'worktree add' &&
  ! grep -q 'up to date' "$work/fetch-now.out" && t=1
check "a failed fetch stops the update and keeps the installed build (rc=$rc)" "$t"

reset v2.0.0
RUN_NAME=A FETCH_STATUS=1 bash "$work/script" --check >"$work/fetch-check.out" 2>&1; rc=$?
t=0
[[ $rc != 0 ]] && ! grep -q 'newest: v2\.0\.0' "$work/fetch-check.out" && t=1
check "--check reports a failed fetch instead of a cached tag (rc=$rc)" "$t"

reset v2.0.0
RUN_NAME=A bash "$work/script" --check >"$work/check.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && $(grep -c 'installed: v2.0.0   newest: v2.0.0' "$work/check.out") == 1 ]] && t=1
check "--check still prints both tags after a good fetch (rc=$rc)" "$t"

# 7. A failed switch of the current link must exit non-zero, say nothing about
# having installed, and leave the old build current.
reset v1.0.0
RUN_NAME=A SWITCH_FAIL=1 bash "$work/script" --now >"$work/switch-fail.out" 2>&1; rc=$?
t=0
[[ $rc != 0 && $(readlink "$ROOT/current") == "$ROOT/releases/v1.0.0" &&
   ! -e $ROOT/update.lock ]] && ! grep -q 'installed v2.0.0' "$work/switch-fail.out" && t=1
check "a failed current-link switch exits non-zero and keeps the old build (rc=$rc)" "$t"

# 8. A failed git worktree add (disk full) is not a patch failure: no open item
# marker and no blame of the patch, and the lock is released.
reset v1.0.0
RUN_NAME=A WORKTREE_STATUS=1 bash "$work/script" --now >"$work/worktree-fail.out" 2>&1; rc=$?
t=0
[[ $rc != 0 && ! -e $ROOT/failed-v2.0.0 && ! -e $ROOT/update.lock &&
   $(readlink "$ROOT/current") == "$ROOT/releases/v1.0.0" ]] &&
  ! grep -q 'patch does not apply' "$work/worktree-fail.out" && t=1
check "a failed worktree add files no patch-failure item and frees the lock (rc=$rc)" "$t"

# 9. TERM during --now (the pipeline subshell) must release the lock at once.
reset v1.0.0
RUN_NAME=A SIDEBAR_TEST_HOLD=1 bash "$work/script" --now >"$work/term.out" 2>&1 &
spid=$!
for _ in $(seq 1 200); do [[ -f $work/A-in-build ]] && break; sleep 0.05; done
# Signal the pipeline subshell and its active child, as a terminal signal does.
# (A non-interactive bash ignores SIGINT on background jobs, so send TERM.)
sub=$(ps -Ao pid=,ppid= | awk -v p="$spid" '$2 == p {print $1}' | head -1)
kpids=$(ps -Ao pid=,ppid= | awk -v p="$sub" '$2 == p {printf "%s ", $1}')
# shellcheck disable=SC2086  # a list of pids to signal at once
kill -TERM $kpids "$sub" 2>/dev/null
wait "$spid" 2>/dev/null; src=$?
for _ in $(seq 1 40); do [[ ! -e $ROOT/update.lock ]] && break; sleep 0.05; done
: >"$work/B-exited"
t=0
[[ $src != 0 && ! -e $ROOT/update.lock ]] && t=1
check "TERM during --now releases the lock (rc=$src lock_left=$([[ -e $ROOT/update.lock ]] && echo yes || echo no))" "$t"
# And the next run can take the lock and finish.
reset v1.0.0
RUN_NAME=A bash "$work/script" --now >"$work/after-term.out" 2>&1; arc=$?
t=0; [[ $arc == 0 && $(readlink "$ROOT/current") == "$ROOT/releases/v2.0.0" ]] && t=1
check "an update right after TERM acquires the lock and succeeds (rc=$arc)" "$t"

echo "work=$work fail=$fail"
exit "$fail"
