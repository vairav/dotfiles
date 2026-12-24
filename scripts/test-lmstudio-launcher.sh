#!/usr/bin/env bash
# Test scripts/install-lmstudio-appimage.sh: the desktop integration must be
# reported the way it actually went, and a launcher that could not be written
# must not be announced as in place.
# Fakes only: uname says Linux, curl never resolves, and the AppImage is a
# stub, so nothing is downloaded and no real launcher is touched.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
script="$root/scripts/install-lmstudio-appimage.sh"
work=$(mktemp -d)
echo "work=$work"
mkdir -p "$work/bin"
export HOME="$work/home"
mkdir -p "$work/tmp"
export TMPDIR="$work/tmp"        # every mktemp of the script lands inside $work
export work

cat >"$work/bin/uname" <<'EOF'
#!/bin/bash
echo "uname $*" >>"$work/calls"
case ${1:-} in
  -s) echo Linux ;;
  -m) echo x86_64 ;;
  *) echo "fake uname: unexpected arguments" >&2; exit 3 ;;
esac
EOF
cat >"$work/bin/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >>"$work/calls"
exit "${CURL_STATUS:-1}"        # no download ever starts from this test
EOF
# Records every removal and moves directories aside, so this test never runs a
# recursive delete of its own.
cat >"$work/bin/rm" <<'EOF'
#!/bin/bash
echo "rm $*" >>"$work/calls"
for a in "$@"; do
  case $a in -*) continue ;; esac
  case $a in
    "$work"/*) ;;
    *) echo "fake rm: refusing to remove $a" >&2; exit 3 ;;
  esac
  [[ -e $a || -L $a ]] || continue
  if [[ -d $a && ! -L $a ]]; then
    mv "$a" "$work/grave.$(basename "$a").$$"   # never a recursive delete here
  else
    "$REAL_RM" -f -- "$a"
  fi
done
EOF
chmod +x "$work/bin/"*
# The real rm, by path: the fake above is on PATH, so `command rm` would find it
# again and recurse.
REAL_RM=$(command -v rm)
export PATH="$work/bin:$PATH"
export REAL_RM

app="$HOME/Applications/LM-Studio.AppImage"
desktop="$HOME/.local/share/applications/lm-studio.desktop"
binlink="$HOME/.local/bin/lm-studio"
icon="$HOME/.local/share/icons/hicolor/512x512/apps/lm-studio.png"

fail=0
check() { if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

# A stub AppImage: it is executable, and its icon extraction fails.
new_fixture() { # new_fixture [icon]
  rm -f "$work/calls" "$desktop" "$binlink" "$icon"
  mkdir -p "$HOME/Applications" "$HOME/.local/bin" \
    "$HOME/.local/share/applications" "$(dirname "$icon")"
  printf '#!/bin/bash\nexit 1\n' >"$app"
  chmod +x "$app"
  [[ ${1:-} == icon ]] && echo fake-icon >"$icon"
  return 0
}

# 1. A normal run writes the launcher and says so.
new_fixture icon
bash "$script" >"$work/ok.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && -f $desktop && -L $binlink && $(readlink "$binlink") == "$app" ]] &&
  grep -q "^Exec=$app %U$" "$desktop" &&
  grep -q '^StartupWMClass=ai.elementlabs.lmstudio$' "$desktop" &&
  grep -q "are in place" "$work/ok.out" && t=1
check "a normal run writes the launcher and the command (rc=$rc)" "$t"

# 2. A launcher that cannot be written must fail, not be announced.
new_fixture icon
chmod 500 "$HOME/.local/share/applications"
bash "$script" >"$work/readonly.out" 2>&1; rc=$?
chmod 755 "$HOME/.local/share/applications"
t=0
[[ $rc != 0 && ! -e $desktop ]] && grep -q "could not write the launcher" "$work/readonly.out" &&
  ! grep -q "are in place" "$work/readonly.out" && t=1
check "an unwritable launcher directory fails the run (rc=$rc)" "$t"

# 3. A command link that cannot be created must fail too.
new_fixture icon
chmod 500 "$HOME/.local/bin"
bash "$script" >"$work/nobin.out" 2>&1; rc=$?
chmod 755 "$HOME/.local/bin"
t=0
[[ $rc != 0 && ! -e $binlink ]] &&
  grep -q "could not create the lm-studio command" "$work/nobin.out" &&
  ! grep -q "are in place" "$work/nobin.out" && t=1
check "an unwritable command directory fails the run (rc=$rc)" "$t"

# 4. A missing icon is a warning only: the launcher still counts as installed.
new_fixture
bash "$script" >"$work/noicon.out" 2>&1; rc=$?
t=0
[[ $rc == 0 && -f $desktop ]] && grep -q "Could not extract the icon" "$work/noicon.out" &&
  grep -q "are in place" "$work/noicon.out" && t=1
check "a missing icon warns and still installs the launcher (rc=$rc)" "$t"

# 5. A failed download keeps the old contract: LM Studio is optional.
new_fixture icon
mv "$app" "$work/moved-appimage"
bash "$script" >"$work/nodownload.out" 2>&1; rc=$?
mv "$work/moved-appimage" "$app"
t=0
[[ $rc == 0 ]] && grep -q "Could not resolve the latest AppImage" "$work/nodownload.out" &&
  ! grep -q "are in place" "$work/nodownload.out" && t=1
check "an unresolvable download still exits 0 (rc=$rc)" "$t"

echo "work=$work fail=$fail"
exit "$fail"
