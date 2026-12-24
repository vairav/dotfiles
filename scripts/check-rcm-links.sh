#!/usr/bin/env bash
#
# Prove that rcm delivered what the repos track.
#
# rcm drops a file without a word when any EXCLUDES pattern matches it, and a
# pattern matches at any depth: `*.md` matches claude/CLAUDE.md, and `zshrc`
# matches config/zshrc/. The file sits in the repo, reads correctly, and never
# reaches the machine. Reading the config cannot show that, so this script
# compares the outcome against the repos, and every tracked file must have a
# stated reason to exist:
#
#   1. Every path in the rcm plan (lsrc) is a symlink to its planned source.
#   2. Every tracked file is one of:
#        - linked, directly or inside a folder that is linked whole
#        - overridden by the same path in an earlier dotfiles directory
#        - in a tag or host folder this machine does not use
#        - left out by a pattern in this machine's ~/.rcrc.local
#        - listed in that repo's .rcm-not-linked
#      Patterns from the base rcrc EXCLUDES are not accepted here and still need
#      .rcm-not-linked, so a bad base pattern cannot silently drop a file.
#      Anything else is a problem, so a new file has to be linked or declared.
#
# Exit status: 0 when clean, 1 when there is a problem or the check cannot run.
# Runs after every rcup (hooks/post-up/40-check-links).

set -uo pipefail

DOTFILES="${DOTFILES:-$HOME/workspace/dotfiles}"
export RCRC="${RCRC:-$DOTFILES/rcrc}"

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

problems=0
problem() {
  echo -e "${RED}[links] $1${NC}" >&2
  problems=$((problems + 1))
}

if ! command -v lsrc >/dev/null 2>&1; then
  echo -e "${RED}[links] lsrc not found, so nothing was checked${NC}" >&2
  exit 1
fi

# rcrc is a shell file, and this reads the values it ends up with.
eval "$(bash -c '. "$RCRC" >/dev/null 2>&1
  printf "DIRS=%q\nACTIVE_TAGS=%q\nHOST=%q\nEFFECTIVE_EXCLUDES=%q\nEFFECTIVE_INCLUDES=%q\n" \
    "${DOTFILES_DIRS:-}" "${TAGS:-}" "${HOSTNAME:-}" "${EXCLUDES:-}" "${INCLUDES:-}"')"

# Sources rcrc with . and source allowlisted for rcrc itself and stubbed for
# anything it sources, so base EXCLUDES are read in the same context ($HOME and
# $DOTFILES_DIRS) whether rcrc loads the local file with `.` or `source`.
eval "$(bash -c '
  function . { if [ "${1:-}" = "$RCRC" ]; then builtin . "$1"; fi; }
  source() { if [ "${1:-}" = "$RCRC" ]; then builtin source "$1"; fi; }
  . "$RCRC" >/dev/null 2>&1
  printf "BASE_EXCLUDES=%q\n" "${EXCLUDES:-}"')"

# Local tokens are the effective tokens that are not in the base EXCLUDES.
# INCLUDES is unused in the real rcrc and mirroring it is not worth the code,
# so accept no local tokens when INCLUDES is non-empty.
base_tokens=()
effective_tokens=()
local_tokens=()
set -f
# shellcheck disable=SC2206
base_tokens=($BASE_EXCLUDES)
# shellcheck disable=SC2153,SC2206
effective_tokens=($EFFECTIVE_EXCLUDES)
if [[ -z "$EFFECTIVE_INCLUDES" ]]; then
  for tok in "${effective_tokens[@]+"${effective_tokens[@]}"}"; do
    in_base=0
    for base in "${base_tokens[@]+"${base_tokens[@]}"}"; do
      if [[ "$tok" == "$base" ]]; then
        in_base=1
        break
      fi
    done
    [[ "$in_base" -eq 0 ]] || continue
    seen=0
    for existing in "${local_tokens[@]+"${local_tokens[@]}"}"; do
      if [[ "$tok" == "$existing" ]]; then
        seen=1
        break
      fi
    done
    [[ "$seen" -eq 0 ]] && local_tokens+=("$tok")
  done
fi
# A local file may replace EXCLUDES instead of adding to it, so a base token
# counts only if it is still in effect.
kept_base=()
for base in "${base_tokens[@]+"${base_tokens[@]}"}"; do
  for tok in "${effective_tokens[@]+"${effective_tokens[@]}"}"; do
    if [[ "$base" == "$tok" ]]; then
      kept_base+=("$base")
      break
    fi
  done
done
base_tokens=("${kept_base[@]+"${kept_base[@]}"}")
set +f

plan="$(lsrc 2>/dev/null)"
# An empty plan means the tool failed. Treating it as "nothing to check" would
# report success on the exact failure this script exists to catch.
if [[ -z "$plan" ]]; then
  echo -e "${RED}[links] lsrc returned an empty plan, so nothing was checked${NC}" >&2
  exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Paths relative to a dotfiles directory, with any tag or host folder removed.
strip_tag_or_host() {
  case "$1" in
    tag-*/* | host-*/*) echo "${1#*/}" ;;
    *) echo "$1" ;;
  esac
}

: >"$tmp/sources"
: >"$tmp/relative"
: >"$tmp/whole"
while IFS=: read -r dest src _; do
  if [[ ! -L "$dest" ]]; then
    problem "not linked: $dest should link to $src"
  elif [[ "$(readlink "$dest")" != "$src" ]]; then
    problem "wrong link: $dest points to $(readlink "$dest"), expected $src"
  fi
  echo "$src" >>"$tmp/sources"
  [[ -d "$src" ]] && echo "$src" >>"$tmp/whole"
  for dir in $DIRS; do
    case "$src" in
      "$dir"/*) strip_tag_or_host "${src#"$dir"/}" >>"$tmp/relative" ;;
    esac
  done
done <<<"$plan"

declared_not_linked() {
  local rel="$1" list="$2" pattern
  [[ -f "$list" ]] || return 1
  while IFS= read -r pattern || [[ -n "$pattern" ]]; do
    case "$pattern" in '' | '#'*) continue ;; esac
    # Unquoted on purpose: the line is a shell pattern, and * matches / here.
    # shellcheck disable=SC2254
    case "$rel" in $pattern) return 0 ;; esac
  done <"$list"
  return 1
}

inside_whole_link() {
  local file="$1" whole
  while IFS= read -r whole; do
    case "$file" in "$whole"/*) return 0 ;; esac
  done <"$tmp/whole"
  return 1
}

# Resolve a token's glob for a dotfiles directory using lsrc's
# dotfiles_dir_excludes rule. Sets MATCHED_GLOB and returns 0 if it applies.
token_glob_for_dir() {
  local tok="$1" dir="$2" dir_pat
  case "$tok" in
    *:*)
      dir_pat="${tok%%:*}"
      MATCHED_GLOB="${tok##*:}"
      if [[ "$dir_pat" != "*" && "$dir_pat" != /* ]]; then
        dir_pat="$PWD/$dir_pat"
      fi
      [[ "$dir_pat" == "*" || "$dir_pat" == "$dir" ]] || return 1
      ;;
    *)
      MATCHED_GLOB="$tok"
      ;;
  esac
  return 0
}

# Echo the first local EXCLUDES token credited for skipping a path below its
# root, following lsrc's top-down walk. At the first level where any effective
# token matches, credit the file only if a local token matches and no base
# token matches. Return 1 if no local token is credited.
local_exclude_token() {
  local rel="$1" dir="$2"
  local tok rest prefix comp first base_matched local_match
  [[ "${#local_tokens[@]}" -gt 0 ]] || return 1
  # lsrc walks with `for f in *`, so it never visits dot-prefixed names.
  case "/$rel" in
    */.*) return 1 ;;
  esac
  rest="$rel"
  prefix=""
  first=1
  while true; do
    case "$rest" in
      */*)
        comp="${rest%%/*}"
        rest="${rest#*/}"
        ;;
      *)
        comp="$rest"
        rest=""
        ;;
    esac
    if [[ "$first" -eq 1 ]]; then
      prefix="./$comp"
      first=0
    else
      prefix="${prefix#./}/$comp"
    fi
    base_matched=0
    for tok in "${base_tokens[@]+"${base_tokens[@]}"}"; do
      token_glob_for_dir "$tok" "$dir" || continue
      # Unquoted on purpose: lsrc matches EXCLUDES tokens with shell case globs.
      # shellcheck disable=SC2254
      case "$prefix" in $MATCHED_GLOB) base_matched=1; break ;; esac
      # shellcheck disable=SC2254
      case "$comp" in $MATCHED_GLOB) base_matched=1; break ;; esac
    done
    local_match=""
    for tok in "${local_tokens[@]}"; do
      token_glob_for_dir "$tok" "$dir" || continue
      # Unquoted on purpose: lsrc matches EXCLUDES tokens with shell case globs.
      # shellcheck disable=SC2254
      case "$prefix" in $MATCHED_GLOB) local_match="$tok"; break ;; esac
      # shellcheck disable=SC2254
      case "$comp" in $MATCHED_GLOB) local_match="$tok"; break ;; esac
    done
    if [[ "$base_matched" -eq 1 || -n "$local_match" ]]; then
      if [[ "$base_matched" -eq 0 ]]; then
        echo "$local_match"
        return 0
      fi
      return 1
    fi
    [[ -n "$rest" ]] || break
  done
  return 1
}

: >"$tmp/local_skipped"
for dir in $DIRS; do
  git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || continue
  while IFS= read -r path; do
    case "$path" in
      tag-*/*)
        tag="${path%%/*}"
        [[ " $ACTIVE_TAGS " == *" ${tag#tag-} "* ]] || continue
        ;;
      host-*/*)
        [[ "${path%%/*}" == "host-$HOST" ]] || continue
        ;;
    esac
    file="$dir/$path"
    rel="$(strip_tag_or_host "$path")"
    grep -Fxq "$file" "$tmp/sources" && continue
    inside_whole_link "$file" && continue
    grep -Fxq "$rel" "$tmp/relative" && continue
    if matched_tok="$(local_exclude_token "$rel" "$dir")"; then
      echo "$matched_tok" >>"$tmp/local_skipped"
      continue
    fi
    declared_not_linked "$rel" "$dir/.rcm-not-linked" && continue
    problem "tracked but not delivered: $file (link it, or list it in .rcm-not-linked)"
  done < <(git -C "$dir" ls-files)
done

skipped_total="$(wc -l <"$tmp/local_skipped" | tr -d ' ')"
if [[ "$skipped_total" -gt 0 ]]; then
  for tok in "${local_tokens[@]}"; do
    count="$(grep -Fxc -e "$tok" "$tmp/local_skipped" || true)"
    if [[ "$count" -eq 1 ]]; then
      echo "[links] Left out on purpose by ~/.rcrc.local: $tok (1 file)"
    elif [[ "$count" -gt 1 ]]; then
      echo "[links] Left out on purpose by ~/.rcrc.local: $tok ($count files)"
    fi
  done
fi

if [[ "$problems" -gt 0 ]]; then
  echo -e "${RED}[links] $problems problem(s): rcm did not deliver what the repos track${NC}" >&2
  exit 1
fi

if [[ "$skipped_total" -gt 0 ]]; then
  echo -e "${GREEN}[links] Clean: $(wc -l <"$tmp/sources" | tr -d ' ') links verified, every tracked file accounted for ($skipped_total left out on purpose)${NC}"
else
  echo -e "${GREEN}[links] Clean: $(wc -l <"$tmp/sources" | tr -d ' ') links verified, every tracked file accounted for${NC}"
fi
exit 0
