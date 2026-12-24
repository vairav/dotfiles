#!/usr/bin/env bash
# Tests for the gh credential helper in gitconfig. They go through `git credential`,
# because git adds the operation (get, store, erase) to the helper command itself.
#
# Needs git. The three Homebrew places are replaced by temporary ones and gh is a
# fake that, like the real one, refuses to run without the operation. No network,
# no real login, no real token.
set -uo pipefail

DOTFILES="$(cd "$(dirname "$0")/.." && pwd)"
GIT=$(command -v git)
work=$(mktemp -d)
mkdir -p "$work/home" "$work/empty" "$work/path" "$work/brew1" "$work/brew2" "$work/brew3"
export GH_LOG="$work/gh.log"
fail=0
check() { if [ "$1" = "$2" ]; then echo "PASS: $3"; else echo "FAIL: $3 (got '$1', want '$2')"; fail=1; fi; }

sed -e "s#/opt/homebrew/bin/gh#$work/brew1/gh#g" -e "s#/usr/local/bin/gh#$work/brew2/gh#g" \
  -e "s#/home/linuxbrew/.linuxbrew/bin/gh#$work/brew3/gh#g" "$DOTFILES/gitconfig" >"$work/gitconfig"
check "$(grep -c "$work/brew1/gh.*$work/brew2/gh.*$work/brew3/gh" "$work/gitconfig")" "2" "both hosts try all three Homebrew places"

fake() {
  cat >"$1" <<'EOF'
#!/bin/sh
printf '%s|%s\n' "$0" "$*" >>"$GH_LOG"
[ $# -eq 3 ] || { echo "accepts 1 arg(s), received $(($# - 2))" >&2; exit 1; }
[ "$3" = get ] && printf 'username=fake\npassword=not-a-real-token\n'
exit 0
EOF
  chmod +x "$1"
}
# cred PATH OPERATION HOST: what git itself does with the helper
cred() {
  : >"$GH_LOG"
  printf 'protocol=https\nhost=%s\n%s\n' "$3" "$([ "$2" = fill ] || printf 'username=fake\npassword=not-a-real-token\n ')" | sed 's/^ $//' |
    env HOME="$work/home" PATH="$1" GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 \
      GIT_ASKPASS='' SSH_ASKPASS='' "$GIT" credential "$2" >"$work/out" 2>"$work/err"
}

# Nothing installed: git gets no password and the reason is on the screen.
cred "$work/empty" fill github.com
check "$?" "128" "without gh git stops"
check "$(grep -c 'gh not found' "$work/err")" "1" "without gh one clear line says so"

# gh only in one Homebrew place, and PATH does not name it.
for n in 3 2 1; do
  fake "$work/brew$n/gh"
  cred "$work/empty" fill github.com
  check "$(grep '^password=' "$work/out")" "password=not-a-real-token" "short PATH: git gets the password from Homebrew place $n"
  check "$(cat "$GH_LOG")" "$work/brew$n/gh|auth git-credential get" "short PATH: place $n was asked to get"
done

# gh on PATH wins, for both hosts and all three operations.
fake "$work/path/gh"
for host in github.com gist.github.com; do
  cred "$work/path" fill "$host"
  check "$(grep '^password=' "$work/out")" "password=not-a-real-token" "$host: git gets the password from gh on PATH"
  check "$(cat "$GH_LOG")" "$work/path/gh|auth git-credential get" "$host: fill asks gh to get"
done
cred "$work/path" approve github.com
check "$(cat "$GH_LOG")" "$work/path/gh|auth git-credential store" "approve asks gh to store"
cred "$work/path" reject github.com
check "$(cat "$GH_LOG")" "$work/path/gh|auth git-credential erase" "reject asks gh to erase"

echo
if [ "$fail" = 0 ]; then echo "test-gh-helper.sh: ALL PASSED (left $work)"; exit 0; else echo "test-gh-helper.sh: FAILED (left $work)" >&2; exit 1; fi
