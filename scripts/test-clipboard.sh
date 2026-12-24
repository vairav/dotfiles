#!/usr/bin/env bash
# Test zsh/common/clipboard.zsh: the copy helpers may only report a copy that
# actually happened. Runs the real file in a clean zsh against fake clipboard
# commands, so the real clipboard of this machine is never touched.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
clip="$root/zsh/common/clipboard.zsh"
work=$(mktemp -d)
echo "work=$work"
if ! command -v zsh >/dev/null 2>&1; then
  echo "FAIL zsh is needed to run this test"
  exit 1
fi
ZSH_BIN=$(command -v zsh)
mkdir -p "$work/bin"
export work

# Fake clipboard commands: they record their arguments and what they received.
for c in pbcopy wl-copy xclip; do
  cat >"$work/bin/$c" <<EOF
#!/bin/bash
{
  echo "argv: $c \$*"
  echo "stdin: \$(cat)"
} >>"\$work/clip.log"
exit "\${CLIP_STATUS:-0}"
EOF
done
cat >"$work/bin/pbpaste" <<'EOF'
#!/bin/bash
echo "pbpaste called" >>"$work/clip.log"
exit "${CLIP_STATUS:-0}"
EOF
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

cat >"$work/driver.zsh" <<'EOF'
# zle and bindkey are stubbed before the file under test is sourced, so the
# test can read the message the widget would have shown.
zle() { print -r -- "zle $*" >>"$ZLE_LOG" }
bindkey() { print -r -- "bindkey $*" >>"$ZLE_LOG" }
OSTYPE="$CASE_OSTYPE"
if [[ -n ${CASE_DISPLAY:-} ]]; then DISPLAY="$CASE_DISPLAY"; else unset DISPLAY; fi
if [[ -n ${CASE_WAYLAND:-} ]]; then WAYLAND_DISPLAY="$CASE_WAYLAND"; else unset WAYLAND_DISPLAY; fi
source "$CLIP"
BUFFER="${ARG:-}"
case "$CASE" in
  copyfile)   copyfile "$ARG" ;;
  copypath)   copypath "$ARG" ;;
  copybuffer) copybuffer ;;
  pathcheck)  copypath "$ARG"; print -r -- "inner-status=$?" ;;
esac
print -r -- "status=$?"
EOF

fail=0
check() { if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

# run CASE OSTYPE ARG [display] [wayland]
run() {
  rm -f "$work/clip.log" "$work/zle.log"
  CLIP="$clip" ZLE_LOG="$work/zle.log" CASE=$1 CASE_OSTYPE=$2 ARG=$3 \
    CASE_DISPLAY=${4:-} CASE_WAYLAND=${5:-} \
    "$ZSH_BIN" -f "$work/driver.zsh" >"$work/$1-$2.out" 2>&1
  rc=$?
  out=$(cat "$work/$1-$2.out")
  status=$(sed -n 's/^status=//p' <<<"$out")
  zlelog=$(cat "$work/zle.log" 2>/dev/null)
  cliplog=$(cat "$work/clip.log" 2>/dev/null)
  return "$rc"
}

target="$work/payload"
printf 'payload text' >"$target"
resolved=$(realpath "$target")

# --- headless: no DISPLAY, no WAYLAND_DISPLAY, not macOS ---------------------
run copyfile linux "$target"
t=0
[[ $status != 0 ]] && ! grep -q '^Copied:' <<<"$out" &&
  grep -q 'No clipboard available' <<<"$out" && t=1
check "headless copyfile fails and says why (status=$status)" "$t"

run copypath linux "$work"
t=0
[[ $status != 0 ]] && ! grep -q '^Copied:' <<<"$out" &&
  grep -q 'No clipboard available' <<<"$out" && t=1
check "headless copypath fails and says why (status=$status)" "$t"

run copybuffer linux 'echo hi'
t=0
[[ $status != 0 ]] && ! grep -q 'Copied to clipboard' <<<"$zlelog" && t=1
check "headless copybuffer does not announce a copy (status=$status)" "$t"

run copyfile linux "$work/absent"
t=0
[[ $status != 0 ]] && grep -q 'File not found' <<<"$out" && t=1
check "a missing file is reported as missing, not as a clipboard problem (status=$status)" "$t"

# --- a working clipboard ----------------------------------------------------
run copyfile darwin25 "$target"
t=0
[[ $status == 0 ]] && grep -q "^Copied: $target" <<<"$out" &&
  grep -q '^stdin: payload text$' <<<"$cliplog" && t=1
check "copyfile copies the contents and reports it (status=$status)" "$t"

run copypath darwin25 "$target"
t=0
[[ $status == 0 ]] && grep -q "^Copied: $resolved" <<<"$out" &&
  grep -q "^stdin: $resolved$" <<<"$cliplog" && t=1
check "copypath copies the resolved path with no trailing newline (status=$status)" "$t"

run copybuffer darwin25 'echo hi'
t=0
[[ $status == 0 ]] && grep -q 'Copied to clipboard' <<<"$zlelog" &&
  grep -q '^stdin: echo hi$' <<<"$cliplog" && t=1
check "copybuffer copies the command line and announces it (status=$status)" "$t"

# --- a clipboard command that fails -----------------------------------------
CLIP_STATUS=1
export CLIP_STATUS
run copyfile darwin25 "$target"
t=0
[[ $status != 0 ]] && ! grep -q '^Copied:' <<<"$out" && t=1
check "a failing pbcopy is not reported as a copy (status=$status)" "$t"

run copypath darwin25 "$target"
t=0
[[ $status != 0 ]] && ! grep -q '^Copied: ' <<<"$out" && t=1
check "a failing pbcopy is not reported for copypath (status=$status)" "$t"

run copybuffer darwin25 'echo hi'
t=0
[[ $status != 0 ]] && ! grep -q 'Copied to clipboard' <<<"$zlelog" && t=1
check "a failing pbcopy is not announced by the widget (status=$status)" "$t"
unset CLIP_STATUS

# copypath used to declare `local path`. zsh ties `path` to PATH, so inside the
# function PATH became the argument and realpath, tr and the clipboard command
# could not be found at all. `local` is scoped to the call, so the only visible
# trace is the failed lookup itself.
run pathcheck darwin25 "$target"
inner=$(sed -n 's/^inner-status=//p' <<<"$out")
t=0
[[ $inner == 0 ]] && ! grep -q 'command not found' <<<"$out" && t=1
check "copypath can still find the commands it calls (inner-status=$inner)" "$t"

# --- the Linux clipboard backends get their own arguments --------------------
run copyfile linux-wayland "$target" "" wayland-1
t=0
[[ $status == 0 ]] && grep -q '^argv: wl-copy $' <<<"$cliplog" && t=1
check "WAYLAND_DISPLAY selects wl-copy (status=$status)" "$t"

run copyfile linux-x11 "$target" ":0" ""
t=0
[[ $status == 0 ]] && grep -q '^argv: xclip -selection clipboard$' <<<"$cliplog" && t=1
check "DISPLAY selects xclip with the clipboard selection (status=$status)" "$t"

echo "work=$work fail=$fail"
exit "$fail"
