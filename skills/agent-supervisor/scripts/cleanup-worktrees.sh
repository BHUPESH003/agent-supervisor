#!/usr/bin/env bash
# List (default) or remove finished agent worktrees of a repo.
#
#   cleanup-worktrees.sh <main-repo-path> [--apply] [--base origin/main] [--allow-ignored]
#
# A worktree is removable only when all of these hold:
#   - its commits are already in the base: an ancestor, or every commit has an equivalent patch there (squash/cherry-pick);
#   - no uncommitted changes to tracked files and no untracked files;
#   - no ignored files except regenerable build output (build/, node_modules/, .gradle/, ...).
#     `git worktree remove --force` deletes ignored files silently, and agents leave real work there:
#     edited .env files, local databases, screenshots, reports. Use --allow-ignored once you've looked;
#   - local config copied in from the main checkout (google-services.json, .env.local, ...) is
#     byte-identical to the main checkout's copy, so deleting it loses nothing;
#   - no running process has its working directory inside it (/proc on Linux, else lsof; if neither
#     can check, the worktree is kept), so you never delete a running agent's folder.
# The base must resolve, or nothing is removable. The main checkout is never touched. The local
# branch is deleted with the worktree; remote branches are left alone.
set -uo pipefail

repo=$1; shift
apply=0 base=origin/main allow_ignored=0
while [ $# -gt 0 ]; do
  case $1 in
    --apply) apply=1 ;;
    --base) base=$2; shift ;;
    --allow-ignored) allow_ignored=1 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done
# Local config that agents copy in but never commit; extend per project.
LOCAL_CONFIG='(^|/)(google-services\.json|GoogleService-Info\.plist|\.env\.local|local\.properties)$'
# Ignored paths that are safe to lose because a build regenerates them; extend per project.
REGENERABLE='(^|/)(build|bin|obj|out|dist|target|node_modules|\.gradle|\.kotlin|\.next|\.turbo|\.cache|\.dart_tool|__pycache__|\.pytest_cache|\.mypy_cache|coverage|\.idea|\.cxx)(/|$)|\.(o|pyc|class)$|(^|/)\.DS_Store$'

git -C "$repo" fetch -q origin 2>/dev/null || echo "warning: fetch failed; checking against the local $base" >&2
git -C "$repo" rev-parse -q --verify "$base^{commit}" >/dev/null \
  || { echo "base $base does not resolve; refusing to judge what is merged" >&2; exit 2; }
main=$(git -C "$repo" rev-parse --show-toplevel)

busy() { # 0 = in use, 1 = free, 2 = can't tell
  local c t
  if [ -d /proc/self ]; then
    for c in /proc/[0-9]*/cwd; do
      t=$(readlink "$c" 2>/dev/null) || continue
      case "$t" in "$1"|"$1"/*) return 0 ;; esac
    done
    return 1
  elif command -v lsof >/dev/null; then
    lsof -a -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | grep -qE "^$1(/|$)" && return 0
    return 1
  fi
  return 2
}

git -C "$repo" worktree list --porcelain | awk '/^worktree /{print substr($0,10)}' | while read -r wt; do
  [ "$wt" = "$main" ] && continue
  [ -d "$wt" ] || { echo "PRUNE    $wt (folder missing)"; continue; }
  branch=$(git -C "$wt" branch --show-current)
  reasons=()
  if ! git -C "$wt" merge-base --is-ancestor HEAD "$base" 2>/dev/null; then
    cherry=$(git -C "$wt" cherry "$base" HEAD 2>/dev/null) || cherry="+ (cherry failed)"
    grep -q '^+' <<<"$cherry" && reasons+=("unmerged commits")
  fi
  st=$(git -C "$wt" status --porcelain --ignored)
  # Tracked changes and untracked files, except local config (checked against main below).
  dirty=$( { grep -Ev '^(!!|\?\?) ' <<<"$st" | cut -c4-; sed -n 's/^?? //p' <<<"$st" | grep -Ev "$LOCAL_CONFIG"; } |
    sed '/^$/d' | head -3 | paste -sd' ' -)
  [ -n "$dirty" ] && reasons+=("uncommitted changes: $dirty")
  ignored=$(sed -n 's/^!! //p' <<<"$st" | grep -Ev "$REGENERABLE" | grep -Ev "$LOCAL_CONFIG")
  if [ -n "$ignored" ] && [ "$allow_ignored" = 0 ]; then
    reasons+=("ignored files that would be deleted: $(head -3 <<<"$ignored" | paste -sd' ' -)$([ "$(wc -l <<<"$ignored")" -gt 3 ] && echo '...')")
  fi
  while read -r f; do
    [ -n "$f" ] || continue
    cmp -s "$wt/$f" "$main/$f" || reasons+=("$f differs from the main checkout's copy")
  done < <(sed -nE 's/^(\?\?|!!) //p' <<<"$st" | grep -E "$LOCAL_CONFIG")
  busy "$wt"; case $? in 0) reasons+=("in use by a running process") ;; 2) reasons+=("can't check if in use (no /proc or lsof)") ;; esac
  if [ ${#reasons[@]} -gt 0 ]; then
    printf 'KEEP     %s [%s]: ' "$wt" "$branch"; printf '%s; ' "${reasons[@]}" | sed 's/; $//'; echo; continue
  fi
  if [ "$apply" = 1 ]; then
    git -C "$repo" worktree remove --force "$wt" && { [ -z "$branch" ] || git -C "$repo" branch -D "$branch" >/dev/null; } \
      && echo "REMOVED  $wt [$branch]"
  else
    echo "REMOVABLE $wt [$branch]"
  fi
done
git -C "$repo" worktree prune
[ "$apply" = 1 ] || echo "(dry run; re-run with --apply to remove the REMOVABLE ones)"
