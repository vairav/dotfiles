#!/bin/sh
# Test rcrc with dash, bash and /bin/sh, and through rcm's own lsrc.
#
# Runs under any of the three shells itself, and sources rcrc in a fresh
# process of each of dash, bash and /bin/sh. rcm sources rcrc from /bin/sh
# (dash on Debian) and runs hooks by their shebangs. rcrc must load
# ~/.rcrc.local with POSIX syntax and keep base EXCLUDES working in rcm.
#
# Uses only temporary HOME folders. lsrc only prints a plan. Real `rcup` runs
# only when RCM_TEST_CONTAINER=1 is set explicitly (for a container run).
# shellcheck disable=SC2016  # single quotes intentionally hold shell snippets
set -u

unset CDPATH
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
echo "work=$work"

fail=0
skipped=0
check() { if [ "$2" = 1 ]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

# 1. rcrc sourced directly by dash, bash and /bin/sh.
for name in dash bash sh; do
  if [ "$name" = sh ]; then sh_bin=/bin/sh; else sh_bin=$(command -v "$name" 2>/dev/null || true); fi
  if [ -z "$sh_bin" ] || [ ! -x "$sh_bin" ]; then
    echo "SKIP rcrc sourced by $name (interpreter not found)"
    skipped=$((skipped + 1))
    continue
  fi

  h="$work/home-$name"
  mkdir -p "$h"
  cat >"$h/.rcrc.local" <<'EOF'
TAGS="desktop linux"
HOSTNAME="test-desk"
EXCLUDES="${EXCLUDES:-} config/kitty config/hypr"
LOCAL_RAN=$(( ${LOCAL_RAN:-0} + 1 ))
EOF
  out=$(HOME="$h" "$sh_bin" -c '
    . "$1" 2>"$2"
    case " ${EXCLUDES:-} " in *" docs "*) d=1 ;; *) d=0 ;; esac
    case " ${EXCLUDES:-} " in *" config/kitty "*) k=1 ;; *) k=0 ;; esac
    case " ${EXCLUDES:-} " in *" config/hypr "*) h=1 ;; *) h=0 ;; esac
    printf "tags=%s|host=%s|ran=%s|d=%s|k=%s|h=%s" \
      "${TAGS:-none}" "${HOSTNAME:-none}" "${LOCAL_RAN:-0}" "$d" "$k" "$h"
  ' sh "$root/rcrc" "$work/err-$name")
  err=$(cat "$work/err-$name")
  t=0
  [ "$out" = "tags=desktop linux|host=test-desk|ran=1|d=1|k=1|h=1" ] && [ -z "$err" ] && t=1
  check "rcrc under $name loads ~/.rcrc.local once with base EXCLUDES (out=$out err=$err)" "$t"

  rm -f "$h/.rcrc.local"
  HOME="$h" "$sh_bin" -ec '. "$1"' sh "$root/rcrc" >"$work/no-local-out-$name" 2>"$work/no-local-err-$name"
  rc=$?
  t=0
  [ "$rc" = 0 ] && [ ! -s "$work/no-local-err-$name" ] && t=1
  check "rcrc under $name with no .rcrc.local exits 0 and silent (rc=$rc)" "$t"
done

# 2. Real lsrc plans with invented homes, exercising rcrc through rcm itself.
if command -v lsrc >/dev/null 2>&1; then
  for prof in server desktop; do
    h="$work/lsrc-home-$prof"
    mkdir -p "$h/workspace"
    ln -s "$root" "$h/workspace/dotfiles"
    ln -s "$root/rcrc" "$h/.rcrc"
    if [ "$prof" = server ]; then
      printf 'TAGS="server"\nHOSTNAME="test-desk"\n' >"$h/.rcrc.local"
    else
      printf 'TAGS="desktop linux"\nHOSTNAME="test-desk"\nEXCLUDES="${EXCLUDES:-} config/kitty config/hypr"\n' >"$h/.rcrc.local"
    fi

    plan_file="$work/lsrc-$prof.out"
    HOME="$h" lsrc >"$plan_file" 2>"$work/lsrc-$prof.err"; rc=$?
    err=$(cat "$work/lsrc-$prof.err")
    t=0
    [ "$rc" = 0 ] && [ -z "$err" ] && [ -s "$plan_file" ] && t=1
    check "lsrc for $prof exits 0 with no stderr (rc=$rc)" "$t"

    t=0
    if [ "$prof" = server ]; then
      if grep -qF "$h/.tmux.conf:$h/workspace/dotfiles/tag-server/tmux.conf" "$plan_file" &&
         grep -qF "$h/.zshrc:$h/workspace/dotfiles/tag-server/zshrc" "$plan_file"; then
        t=1
      fi
      label="lsrc for server maps tag-server overrides of tmux.conf and zshrc"
    else
      if grep -qF "$h/.config/zshrc/custom/20-customization:$h/workspace/dotfiles/tag-linux/" "$plan_file" &&
         grep -qF "$h/.tmux.conf:$h/workspace/dotfiles/tmux.conf" "$plan_file" &&
         ! grep -qF "$h/.config/kitty/" "$plan_file"; then
        t=1
      fi
      label="lsrc for desktop links tag-linux and excludes ml4w kitty and hypr"
    fi
    check "$label" "$t"

    t=0
    bad=0
    for p in ".docs/" ".packages/" ".ml4w/" ".zsh/" ".tmux/" ".config/hypr/" ".README.md:" ".ssh/" ".zprofile:"; do
      if grep -qF "$h/$p" "$plan_file"; then bad=1; fi
    done
    [ "$bad" = 0 ] && t=1
    check "lsrc for $prof honors base EXCLUDES and skips unselected tags (bad=$bad)" "$t"
  done

  # A second dotfiles folder keeps its own ssh files, also in tag and host folders.
  h="$work/lsrc-home-second"
  mkdir -p "$h/workspace/second/ssh" "$h/workspace/second/tag-server/ssh" \
    "$h/workspace/second/host-test-desk/ssh"
  ln -s "$root" "$h/workspace/dotfiles"
  ln -s "$root/rcrc" "$h/.rcrc"
  for f in ssh/root-file tag-server/ssh/tag-file host-test-desk/ssh/host-file; do
    echo x >"$h/workspace/second/$f"
  done
  printf 'TAGS="server"\nHOSTNAME="test-desk"\nDOTFILES_DIRS="$HOME/workspace/second $HOME/workspace/dotfiles"\n' >"$h/.rcrc.local"
  n=$(HOME="$h" lsrc | grep -c "^$h/\.ssh/")
  t=0; [ "$n" = 3 ] && t=1
  check "a second dotfiles folder keeps its three ssh files and gets none from here (n=$n)" "$t"
else
  echo "SKIP lsrc checks (lsrc not installed)"
  skipped=$((skipped + 1))
fi

# 3. Container-only real rcup run with hooks, and the check-links hook script.
if [ "${RCM_TEST_CONTAINER:-0}" = 1 ]; then
  case "$work" in /tmp/*) ;; *) echo "FAIL container mode requires /tmp work dir"; exit 1 ;; esac
  h=$(mktemp -d "$work/rcup-home.XXXXXX")
  mkdir -p "$h/workspace"
  cp -R "$root" "$h/workspace/dotfiles"
  # Replace a copied .git worktree pointer file with a real git repo.
  mv "$h/workspace/dotfiles/.git" "$work/git-pointer-moved" 2>/dev/null || true
  git -C "$h/workspace/dotfiles" init -q
  git -C "$h/workspace/dotfiles" add .
  git -C "$h/workspace/dotfiles" -c user.name=Test -c user.email=unused commit -qm fixture
  ln -s "$h/workspace/dotfiles/rcrc" "$h/.rcrc"
  printf 'TAGS="desktop linux"\nHOSTNAME="test-desk"\nEXCLUDES="${EXCLUDES:-} config/kitty config/hypr"\n' >"$h/.rcrc.local"
  mkdir -p "$h/.config/i3"
  printf 'original i3\n' >"$h/.config/i3/config"

  HOME="$h" RCRC="$h/.rcrc" bash "$h/workspace/dotfiles/scripts/backup-rcm.sh" >"$work/backup.log" 2>&1
  b_rc=$?
  HOME="$h" RCRC="$h/.rcrc" rcup -f >"$work/rcup.log" 2>&1; r_rc=$?
  t=0
  [ "$b_rc" = 0 ] && [ "$r_rc" = 0 ] && [ "$(readlink "$h/.config/i3/config")" = "$h/workspace/dotfiles/tag-linux/config/i3/config" ] && t=1
  check "real rcup -f in container links tag files and runs all post-up hooks (rc=$b_rc/$r_rc)" "$t"

  HOME="$h" RCRC="$h/.rcrc" DOTFILES="$h/workspace/dotfiles" bash "$h/workspace/dotfiles/scripts/check-rcm-links.sh" >"$work/check.log" 2>&1
  c_rc=$?
  t=0
  [ "$c_rc" = 0 ] && grep -q 'Clean:' "$work/check.log" && t=1
  check "check-rcm-links.sh passes on the linked container home (rc=$c_rc)" "$t"
  if [ "$t" != 1 ]; then cat "$work/check.log"; fi
fi

echo "work=$work fail=$fail skipped=$skipped"
exit "$fail"
