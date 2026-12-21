#!/usr/bin/env bash
#
# Self-contained tests for scripts/check-rcm-links.sh.
#
# Creates a temporary HOME, a temporary dotfiles git repo, and fake rcrc and
# rcrc.local files, then runs rcup -f and check-rcm-links.sh against them.
# Requires only git, lsrc, rcup, and bash.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CHECK_SCRIPT="$SCRIPT_DIR/check-rcm-links.sh"

for cmd in git lsrc rcup; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "FAIL: required command not found: $cmd" >&2
    exit 1
  fi
done

passed=0
failed=0

pass() {
  echo "PASS: $1"
  passed=$((passed + 1))
}

fail() {
  echo "FAIL: $1" >&2
  failed=$((failed + 1))
}

# Build a fresh temp environment for one test case.
# Sets global WORK, FAKE_HOME, REPO, RCRC_FILE, and LOCAL_FILE.
setup_case() {
  WORK="$(mktemp -d)"
  FAKE_HOME="$WORK/home"
  REPO="$WORK/dotfiles"
  RCRC_FILE="$WORK/rcrc"
  LOCAL_FILE="$WORK/rcrc.local"
  mkdir -p "$FAKE_HOME" "$REPO"

  HOME="$FAKE_HOME" GIT_CONFIG_NOSYSTEM=1 git -C "$REPO" init -q
  HOME="$FAKE_HOME" GIT_CONFIG_NOSYSTEM=1 git -C "$REPO" config user.email "test@example.com"
  HOME="$FAKE_HOME" GIT_CONFIG_NOSYSTEM=1 git -C "$REPO" config user.name "Test User"

  printf '.rcm-not-linked\n' >"$REPO/.rcm-not-linked"
  HOME="$FAKE_HOME" GIT_CONFIG_NOSYSTEM=1 git -C "$REPO" add .rcm-not-linked
  HOME="$FAKE_HOME" GIT_CONFIG_NOSYSTEM=1 git -C "$REPO" commit -q -m "Initial commit"

  : >"$LOCAL_FILE"
}

write_rcrc() {
  local base_excludes="$1"
  local tags="$2"
  cat >"$RCRC_FILE" <<EOF
DOTFILES_DIRS="$REPO"
TAGS="$tags"
HOSTNAME="testhost"
EXCLUDES="$base_excludes"
source "$LOCAL_FILE"
EOF
}

commit_repo() {
  HOME="$FAKE_HOME" GIT_CONFIG_NOSYSTEM=1 git -C "$REPO" add -A
  HOME="$FAKE_HOME" GIT_CONFIG_NOSYSTEM=1 git -C "$REPO" commit -q -m "Add fixture files"
}

run_rcup() {
  local name="$1"
  if ! HOME="$FAKE_HOME" DOTFILES="$REPO" RCRC="$RCRC_FILE" rcup -f >/dev/null 2>&1; then
    fail "$name (rcup exited non-zero)"
    return 1
  fi
  return 0
}

run_check() {
  HOME="$FAKE_HOME" GIT_CONFIG_NOSYSTEM=1 DOTFILES="$REPO" RCRC="$RCRC_FILE" \
    bash "$CHECK_SCRIPT" 2>&1
}

assert_case() {
  local name="$1" expected_status="$2" expected_text="$3"
  local output status
  output="$(run_check)"
  status=$?
  if [[ "$status" -ne "$expected_status" ]]; then
    fail "$name (expected exit $expected_status, got $status)"
    echo "  output: $output" >&2
  elif ! grep -Fq "$expected_text" <<<"$output"; then
    fail "$name (expected output containing: $expected_text)"
    echo "  output: $output" >&2
  else
    pass "$name"
  fi
  rm -rf "$WORK"
}

# Case 1: Clean case with a few linked files and no local excludes.
setup_case
mkdir -p "$REPO/config/app"
printf 'one\n' >"$REPO/bashrc"
printf 'two\n' >"$REPO/config/app/settings.conf"
commit_repo
write_rcrc ".git .rcm-not-linked rcrc rcrc.local" ""
if run_rcup "clean case with no local excludes"; then
  assert_case "clean case with no local excludes" 0 "[links] Clean:"
else
  rm -rf "$WORK"
fi

# Case 2: File under config/kitty excluded only by rcrc.local.
setup_case
mkdir -p "$REPO/config/kitty" "$REPO/config/app"
printf 'font_size 12\n' >"$REPO/config/kitty/kitty.conf"
printf 'theme dark\n' >"$REPO/config/kitty/theme.conf"
printf 'ok\n' >"$REPO/config/app/settings.conf"
commit_repo
# shellcheck disable=SC2016
printf 'EXCLUDES="$EXCLUDES config/kitty"\n' >"$LOCAL_FILE"
write_rcrc ".git .rcm-not-linked rcrc rcrc.local" ""
if run_rcup "config/kitty excluded by rcrc.local"; then
  assert_case "config/kitty excluded by rcrc.local" 0 \
    "[links] Left out on purpose by ~/.rcrc.local: config/kitty (2 files)"
else
  rm -rf "$WORK"
fi

# Case 3: Root zshrc and tag-linux/config/zshrc/custom/x both excluded by zshrc.
setup_case
mkdir -p "$REPO/tag-linux/config/zshrc/custom" "$REPO/config/app"
printf '# root zshrc\n' >"$REPO/zshrc"
printf '# custom zsh\n' >"$REPO/tag-linux/config/zshrc/custom/x"
printf 'ok\n' >"$REPO/config/app/settings.conf"
commit_repo
# shellcheck disable=SC2016
printf 'EXCLUDES="$EXCLUDES zshrc"\n' >"$LOCAL_FILE"
write_rcrc ".git .rcm-not-linked rcrc rcrc.local" "linux"
if run_rcup "zshrc matches at root and at depth"; then
  assert_case "zshrc matches at root and at depth" 0 \
    "[links] Left out on purpose by ~/.rcrc.local: zshrc (2 files)"
else
  rm -rf "$WORK"
fi

# Case 4: config/kitty excluded by BASE rcrc EXCLUDES without .rcm-not-linked.
setup_case
mkdir -p "$REPO/config/kitty" "$REPO/config/app"
printf 'font_size 12\n' >"$REPO/config/kitty/kitty.conf"
printf 'ok\n' >"$REPO/config/app/settings.conf"
commit_repo
write_rcrc ".git .rcm-not-linked rcrc rcrc.local config/kitty" ""
if run_rcup "base EXCLUDES still reported as problem"; then
  assert_case "base EXCLUDES still reported as problem" 1 "tracked but not delivered"
else
  rm -rf "$WORK"
fi

# Case 5: Local DIR:pattern for a different directory does not exclude.
setup_case
mkdir -p "$REPO/config/kitty" "$REPO/config/app"
printf 'font_size 12\n' >"$REPO/config/kitty/kitty.conf"
printf 'ok\n' >"$REPO/config/app/settings.conf"
commit_repo
# shellcheck disable=SC2016
printf 'EXCLUDES="$EXCLUDES /nonexistent/other-dotfiles:config/kitty"\n' >"$LOCAL_FILE"
write_rcrc ".git .rcm-not-linked rcrc rcrc.local config/kitty" ""
if run_rcup "DIR:pattern for a different directory does not exclude"; then
  assert_case "DIR:pattern for a different directory does not exclude" 1 "tracked but not delivered"
else
  rm -rf "$WORK"
fi

# Case 6: Real missing link after rcup.
setup_case
mkdir -p "$REPO/config/app"
printf 'one\n' >"$REPO/bashrc"
printf 'two\n' >"$REPO/config/app/settings.conf"
commit_repo
write_rcrc ".git .rcm-not-linked rcrc rcrc.local" ""
if run_rcup "missing symlink is reported"; then
  if [[ ! -L "$FAKE_HOME/.bashrc" ]]; then
    fail "missing symlink is reported (expected $FAKE_HOME/.bashrc symlink before deleting)"
    rm -rf "$WORK"
  else
    rm -f "$FAKE_HOME/.bashrc"
    assert_case "missing symlink is reported" 1 "not linked"
  fi
else
  rm -rf "$WORK"
fi

# Case 7: Base pattern config/kitty stops lsrc before local pattern kitty.conf.
setup_case
mkdir -p "$REPO/config/kitty" "$REPO/config/app"
printf 'font_size 12\n' >"$REPO/config/kitty/kitty.conf"
printf 'ok\n' >"$REPO/config/app/settings.conf"
commit_repo
# shellcheck disable=SC2016
printf 'EXCLUDES="$EXCLUDES kitty.conf"\n' >"$LOCAL_FILE"
write_rcrc ".git .rcm-not-linked rcrc rcrc.local config/kitty" ""
if run_rcup "base parent pattern wins over local child pattern"; then
  assert_case "base parent pattern wins over local child pattern" 1 "tracked but not delivered"
else
  rm -rf "$WORK"
fi

# Case 8: Root-only pattern ./config skips config/app/settings.conf but links outer/config/app/settings.conf.
setup_case
mkdir -p "$REPO/config/app" "$REPO/outer/config/app"
printf 'root\n' >"$REPO/config/app/settings.conf"
printf 'outer\n' >"$REPO/outer/config/app/settings.conf"
commit_repo
# shellcheck disable=SC2016
printf 'EXCLUDES="$EXCLUDES ./config"\n' >"$LOCAL_FILE"
write_rcrc ".git .rcm-not-linked rcrc rcrc.local" ""
if run_rcup "root-only ./config pattern"; then
  if [[ ! -e "$FAKE_HOME/.outer/config/app/settings.conf" ]]; then
    fail "root-only ./config pattern (outer/config/app/settings.conf not linked)"
    rm -rf "$WORK"
  else
    assert_case "root-only ./config pattern" 0 "./config (1 file)"
  fi
else
  rm -rf "$WORK"
fi

# Case 9: Local token built from a base variable ($DOTFILES_DIRS).
setup_case
mkdir -p "$REPO/config/kitty" "$REPO/config/app"
printf 'font_size 12\n' >"$REPO/config/kitty/kitty.conf"
printf 'ok\n' >"$REPO/config/app/settings.conf"
commit_repo
# shellcheck disable=SC2016
printf 'EXCLUDES="$EXCLUDES $DOTFILES_DIRS:config/kitty"\n' >"$LOCAL_FILE"
write_rcrc ".git .rcm-not-linked rcrc rcrc.local" ""
if run_rcup "local token using DOTFILES_DIRS variable"; then
  assert_case "local token using DOTFILES_DIRS variable" 0 \
    "$REPO:config/kitty (1 file)"
else
  rm -rf "$WORK"
fi

# Case 10: Dot-named tracked file is never visited by lsrc and gets no local credit.
setup_case
mkdir -p "$REPO/config"
printf 'secret\n' >"$REPO/config/.private"
printf 'ok\n' >"$REPO/config/public"
commit_repo
# shellcheck disable=SC2016
printf 'EXCLUDES="$EXCLUDES .private"\n' >"$LOCAL_FILE"
write_rcrc ".git .rcm-not-linked rcrc rcrc.local" ""
if run_rcup "dot-named file gets no local credit"; then
  assert_case "dot-named file gets no local credit" 1 "tracked but not delivered"
else
  rm -rf "$WORK"
fi

# Case 11: A local file that replaces EXCLUDES drops the base config/kitty rule,
# so only the local kitty.conf rule is in effect and gets the credit.
setup_case
mkdir -p "$REPO/config/kitty"
printf 'kitty\n' >"$REPO/config/kitty/kitty.conf"
printf 'other\n' >"$REPO/config/kitty/other.conf"
commit_repo
printf 'EXCLUDES=".git .rcm-not-linked rcrc rcrc.local kitty.conf"\n' >"$LOCAL_FILE"
write_rcrc ".git .rcm-not-linked rcrc rcrc.local config/kitty" ""
if run_rcup "local file that replaces EXCLUDES"; then
  assert_case "local file that replaces EXCLUDES" 0 "kitty.conf (1 file)"
else
  rm -rf "$WORK"
fi

echo "Summary: $passed passed, $failed failed"
[[ "$failed" -eq 0 ]]
