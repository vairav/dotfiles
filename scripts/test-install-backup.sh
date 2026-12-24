#!/usr/bin/env bash
# Run the installer's link phase against a real plan in a temporary home.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
export HOME="$work/home"
mkdir -p "$HOME/.config/zed" "$work/bin" "$work/repo/config/zed"
printf 'DOTFILES_DIRS="%s"\nEXCLUDES="rcrc"\n' "$work/repo" > "$work/repo/rcrc"
echo tracked > "$work/repo/config/zed/settings.json"
echo local > "$HOME/.config/zed/settings.json"
echo keep > "$HOME/.config/zed/other"
ln -s missing "$HOME/.zshrc"
# Keep the source of any support scripts outside the fixture plan.
sed '/^main "\$@"/d' "$root/install.sh" > "$work/installer"
cat >> "$work/installer" <<'EOF'
DOTFILES_DIR="$root"
export PATH="$work/bin:$PATH"
link_dotfiles
EOF
export work root
# Point both commands at the fixture configuration.
cat > "$work/bin/lsrc" <<'EOF'
#!/bin/bash
case $mode in
  failed) echo "$HOME/.config/zed/settings.json:$work/repo/config/zed/settings.json"; exit 1 ;;
  empty) exit 0 ;;
  invalid) echo "$HOME/../outside:$work/repo/config/zed/settings.json"; exit 0 ;;
esac
RCRC="$work/repo/rcrc" exec "$real_lsrc" "$@"
EOF
cat > "$work/bin/rcup" <<'EOF'
#!/bin/bash
echo called > "$work/called"
# Never let the real tool overwrite the test file.
[[ ! -e "$HOME/.config/zed/settings.json" ]] || exit 2
RCRC="$work/repo/rcrc" exec "$real_rcup" "$@"
EOF
real_lsrc=$(command -v lsrc)
real_rcup=$(command -v rcup)
export real_lsrc real_rcup
chmod +x "$work/bin/"*
export mode
mode=ok
bash "$work/installer" --skip-rcup >/dev/null
[[ -L "$HOME/.zshrc" && ! -e "$work/called" ]]
if ! bash "$work/installer"; then
  echo 'FAIL forced linking started before the editor settings were saved'
  exit 1
fi
[[ -L "$HOME/.config/zed/settings.json" && $(cat "$HOME/.config/zed/settings.json") == tracked ]]
[[ $(cat "$HOME"/.backup/*/.config/zed/settings.json) == local ]]
[[ $(cat "$HOME/.config/zed/other") == keep && -L "$HOME/.zshrc" ]]
mv "$work/called" "$work/first"
mv "$HOME/.config/zed/settings.json" "$work/link"
echo retry > "$HOME/.config/zed/settings.json"
for mode in failed empty invalid blocked; do
  if [[ $mode == blocked ]]; then
    mv "$HOME/.backup" "$work/saved"
    echo blocked > "$HOME/.backup"
  fi
  if bash "$work/installer" > "$work/$mode.log" 2>&1 || [[ -e "$work/called" ]]; then
    echo "FAIL rcup was not stopped for $mode"
    exit 1
  fi
  [[ $(cat "$HOME/.config/zed/settings.json") == retry ]]
done
# A linked parent can make a planned destination the tracked file itself.
mv "$HOME/.backup" "$work/blocked-file"
mv "$HOME/.config/zed" "$work/old"
ln -s "$work/repo/config/zed" "$HOME/.config/zed"
mode=ok
if bash "$work/installer" > "$work/alias.log" 2>&1 || [[ -e "$work/called" ]]; then
  echo 'FAIL destination aliases the tracked source'
  exit 1
fi
[[ $(cat "$work/repo/config/zed/settings.json") == tracked ]]
echo 'PASS planned backups, unrelated files, skipped linking and failure handling'
