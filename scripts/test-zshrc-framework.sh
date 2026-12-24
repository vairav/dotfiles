#!/usr/bin/env bash
# Test zsh/zshrc: the framework named in ~/.zshrc.local must be the one that
# initializes, and that file must still override the aliases sourced after it.
# The fixture is a stub tree in a temporary home, so no framework is downloaded
# and nothing outside the temporary folder is touched. Requires zsh.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
echo "work=$work"
if ! command -v zsh >/dev/null 2>&1; then
  echo "FAIL zsh is needed to run this test"
  exit 1
fi
ZSH_BIN=$(command -v zsh)

fixture="$work/home"
dotfiles="$fixture/workspace/dotfiles"
mkdir -p "$dotfiles/zsh/common" "$dotfiles/zsh/functions" \
  "$dotfiles/zsh/frameworks/zim" "$dotfiles/zsh/frameworks/omz" "$dotfiles/zsh/frameworks/plain"
cp "$root/zsh/zshrc" "$dotfiles/zsh/zshrc"
for f in history keybindings exports clipboard; do
  echo "SOURCED+=($f)" >"$dotfiles/zsh/common/$f.zsh"
done
cat >"$dotfiles/zsh/common/tools.zsh" <<'EOF'
SOURCED+=(tools)
compdef() { COMPDEF_CALLS=$(( ${COMPDEF_CALLS:-0} + 1 )); }
fbr() {
  print -r -- fbr-body
}
flog() {
  print -r -- flog-body
}
fe() {
  print -r -- fe-body
}
EOF
# aliases.zsh stands in for the eza aliases the real file defines after the
# framework, which is the ordering the local file must still win against.
echo "SOURCED+=(aliases); alias ll='fixture-eza-ll'" >"$dotfiles/zsh/common/aliases.zsh"
for fw in zim omz plain; do
  echo "INITIALIZED=$fw; SOURCED+=(framework-$fw)" >"$dotfiles/zsh/frameworks/$fw/init.zsh"
done
echo "VAULT=yes; SOURCED+=(vault)" >"$fixture/.zshrc.vault"

# Runs the fixture zshrc in a clean zsh and reports what it decided.
# shellcheck disable=SC2016  # the single-quoted body is zsh code, not bash
probe() {
  HOME="$fixture" "$ZSH_BIN" -f -c '
    setopt aliases
    SOURCED=()
    source $HOME/workspace/dotfiles/zsh/zshrc
    print -r -- "initialized=${INITIALIZED:-none}"
    print -r -- "requested=${ZSH_FRAMEWORK:-unset}"
    print -r -- "vault=${VAULT:-no}"
    print -r -- "ll=$(alias ll 2>/dev/null)"
    print -r -- "sourced=${SOURCED[*]}"
    print -r -- "count=${COUNT:-0} compdef_calls=${COMPDEF_CALLS:-0} funcs=$+functions[fbr],$+functions[flog],$+functions[fe]"
  ' 2>&1
}
field() { sed -n "s/^$1=//p" <<<"$2" | head -1; }

fail=0
check() { if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

# 1. The documented way to choose a framework: a line in ~/.zshrc.local.
echo 'ZSH_FRAMEWORK=plain' >"$fixture/.zshrc.local"
out=$(probe)
t=0
[[ $(field initialized "$out") == plain && $(field requested "$out") == plain ]] && t=1
check "ZSH_FRAMEWORK=plain in the local file selects plain ($(field initialized "$out"))" "$t"

# 2. That file runs exactly once, at the end, so it still overrides what is
# sourced between the framework and it while its framework choice counts early.
printf "ZSH_FRAMEWORK=plain\nalias ll='local-ll'\nSOURCED+=(local)\n" >"$fixture/.zshrc.local"
out=$(probe)
order=$(field sourced "$out")
t=0
want="history keybindings exports clipboard framework-plain aliases tools vault local"
[[ $(field initialized "$out") == plain && $(field ll "$out") == "ll=local-ll" &&
   $order == "$want" ]] && t=1
check "the local file still wins over the aliases sourced after the framework" "$t"
[[ $t == 1 ]] || echo "  order was: $order"

# 3. No local file: the documented default.
rm -f "$fixture/.zshrc.local"
out=$(probe)
t=0
[[ $(field initialized "$out") == zim && $(field requested "$out") == zim ]] && t=1
check "with no local file the default framework initializes ($(field initialized "$out"))" "$t"

# 4. The private vault file is still read.
t=0; [[ $(field vault "$out") == yes ]] && t=1
check "the vault file is still sourced" "$t"

# 5. The environment can still choose, and the order stays framework first.
out=$(ZSH_FRAMEWORK=omz probe)
t=0
[[ $(field initialized "$out") == omz ]] &&
  [[ $(field sourced "$out") == *framework-omz*aliases* ]] && t=1
check "ZSH_FRAMEWORK in the environment selects the framework ($(field initialized "$out"))" "$t"

# 6. An unknown name warns and falls back instead of leaving no framework.
echo 'ZSH_FRAMEWORK=nonsense' >"$fixture/.zshrc.local"
out=$(probe)
t=0
[[ $(field initialized "$out") == plain ]] && grep -q 'Unknown ZSH_FRAMEWORK' <<<"$out" && t=1
check "an unknown framework warns and falls back to plain ($(field initialized "$out"))" "$t"

# 7. Aliases and completion lines in the local file must not break functions
# defined by tools, compdef must already exist, and the file must run once.
cat >"$fixture/.zshrc.local" <<'EOF'
export ZSH_FRAMEWORK="plain"
alias fbr='x'
compdef _fbr fbr
COUNT=$(( ${COUNT:-0} + 1 ))
EOF
out=$(probe)
t=0
grep -q '^count=1 compdef_calls=1 funcs=1,1,1$' <<<"$out" &&
  ! grep -q -e 'command not found' -e 'defining function based on alias' -e 'parse error' <<<"$out" && t=1
check "the local file runs once after compdef and tools, with aliases harmless" "$t"
[[ $t == 1 ]] || echo "$out"

echo "work=$work fail=$fail"
exit "$fail"
