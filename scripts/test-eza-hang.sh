#!/usr/bin/env bash
# Tests for ls, ll, la and lt. eza without a path reads its standard input to the
# end, so it hangs on an open socket or pipe and lists nothing for /dev/null. The
# functions may call eza only when input and output are both a terminal.
#
# Needs zsh, timeout and python3 (socket and pty). eza is a fake that waits on its
# input like the real one. HOME is temporary, so the real ~/.zshrc never loads.
set -uo pipefail

DOTFILES="$(cd "$(dirname "$0")/.." && pwd)"
ALIASES="$DOTFILES/zsh/common/aliases.zsh"
work=$(mktemp -d)
export HOME="$work/home"
mkdir -p "$HOME/workspace" "$work/bin" "$work/dir" "$work/comp"
ln -s "$DOTFILES" "$HOME/workspace/dotfiles"
touch "$work/dir/a" "$work/dir/.hidden"
printf '#compdef eza\n' >"$work/comp/_eza"
cat >"$work/bin/eza" <<EOF
#!/bin/sh
echo "\$*" >>"$work/eza-ran"
for a in "\$@"; do case \$a in -*) ;; *) echo fake-eza; exit 0 ;; esac; done
[ -t 0 ] || cat >/dev/null
echo fake-eza
EOF
chmod +x "$work/bin/eza"
ZSH_BIN=$(command -v zsh)
SAFE="$work/bin:/usr/bin:/bin"

fail=0
check() { if [ "$1" = "$2" ]; then echo "PASS: $3"; else echo "FAIL: $3 (got '$1', want '$2')"; fail=1; fi; }

# run MODE FILE COMMAND: load FILE, then run COMMAND in the test folder. The command goes
# through eval, or zsh would read it before an alias from FILE exists. MODE socket: open
# socket in, pipe out. null: /dev/null in, pipe out. pty: terminal for both. ptyin: open
# socket in, terminal out. ptynull: /dev/null in, terminal out.
cat >"$work/run.py" <<'PY'
import os, pty, socket, subprocess, sys
mode, zsh, path, cwd, load, cmd = sys.argv[1:7]
a, b = socket.socketpair()
m, s = pty.openpty()
null = open(os.devnull)
p = subprocess.Popen([zsh, "-f", "-c", f"source {load!r}; cd {cwd!r}; eval {cmd!r}"],
                     stdin={"socket": b, "ptyin": b, "pty": s}.get(mode, null),
                     stdout=s if mode.startswith("pty") else subprocess.PIPE, stderr=subprocess.DEVNULL,
                     env=dict(os.environ, PATH=path), start_new_session=True)
try:
    out = p.communicate(timeout=5)[0]
    rc = p.returncode
except subprocess.TimeoutExpired:
    os.killpg(p.pid, 9)
    out, rc = b"", "HANG"
if mode.startswith("pty"):
    os.set_blocking(m, False)
    try:
        out = os.read(m, 65536)
    except OSError:
        out = b""
print(f"rc={rc}", *(out or b"").decode().split())
PY
run() { rm -f "$work/eza-ran"; python3 "$work/run.py" "$1" "$ZSH_BIN" "$SAFE" "$work/dir" "$2" "$3"; }
eza_ran() { [ -f "$work/eza-ran" ] && echo yes || echo no; }

# A saved snapshot, built the way an agent CLI builds it: functions, then aliases.
cat >"$work/snap.zsh" <<EOF
source '$ALIASES'
typeset +f | while read -r f; do typeset -f "\$f"; done
alias | sed 's/^/alias -- /'
EOF
PATH="$SAFE" "$ZSH_BIN" -f "$work/snap.zsh" >"$work/snapshot"

for src in "$ALIASES" "$work/snapshot"; do
  n=$(basename "$src")
  for mode in socket null; do
    check "$(run $mode "$src" ls) eza=$(eza_ran)" "rc=0 a eza=no" "$n: ls, $mode input, output to a pipe"
    check "$(run $mode "$src" 'ls -t') eza=$(eza_ran)" "rc=0 a eza=no" "$n: ls -t, $mode input, output to a pipe"
    check "$(run $mode "$src" la) eza=$(eza_ran)" "rc=0 . .. .hidden a eza=no" "$n: la, $mode input, output to a pipe"
    check "$(run $mode "$src" lt) eza=$(eza_ran)" "rc=0 . .. .hidden a eza=no" "$n: lt, $mode input, output to a pipe"
    check "$(run $mode "$src" 'll | grep -c hidden') eza=$(eza_ran)" "rc=0 1 eza=no" "$n: ll shows hidden files, $mode input, output to a pipe"
  done
  for mode in ptyin ptynull; do
    check "$(run $mode "$src" ls) eza=$(eza_ran)" "rc=0 a eza=no" "$n: ls, $mode"
  done
  for c in ls ll la lt; do
    check "$(run pty "$src" $c)" "rc=0 fake-eza" "$n: $c on a terminal is eza"
  done
done

# Both files load again in a shell that still has the old aliases, and completion
# offers the options of eza, as it did for the aliases.
for f in "$ALIASES" "$DOTFILES/tag-server/zshrc"; do
  names="ls ll la"; [ "$f" = "$ALIASES" ] && names="ls ll la lt"
  got=$(PATH="$SAFE" "$ZSH_BIN" -fic "fpath=('$work/comp' \$fpath); autoload -Uz compinit; compinit -u -D
    alias ls='eza' ll='eza -al' la='eza -a' lt='eza'
    source '$f'
    for n in $names; do print -r -- \"\$n \$(whence -w \$n | cut -d' ' -f2) \$_comps[\$n]\"; done" </dev/null 2>/dev/null | tr '\n' ',')
  want=$(for n in $names; do printf '%s function _eza,' "$n"; done)
  check "$got" "$want" "$(basename "$(dirname "$f")")/$(basename "$f"): loads over old aliases, completes as eza"
done

echo
if [ "$fail" = 0 ]; then echo "test-eza-hang.sh: ALL PASSED (left $work)"; exit 0; else echo "test-eza-hang.sh: FAILED (left $work)" >&2; exit 1; fi
