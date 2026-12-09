#!/usr/bin/env bash
# Integration conflict detection across the agent worktrees of a repo, before you combine them.
#
#   conflicts.sh [<main-repo-path>] [--base origin/main]
#
# Reports, for every agent worktree (not the main checkout):
#   BASE     its branch no longer merges cleanly into the base (other PRs landed meanwhile);
#   PAIR     two branches conflict with each other when merged (a real textual conflict);
#   OVERLAP  a file touched by more than one agent, committed or not (a likely semantic clash
#            even when git merges it cleanly: check it by hand);
#   OWNS     a file changed outside the agent's declared ownership (AGENT_OWNS at launch).
# The merge checks use `git merge-tree --write-tree` (git 2.38+); nothing is checked out or written
# to any branch. Exit 1 when anything was found.
set -uo pipefail

repo=. base=origin/main
while [ $# -gt 0 ]; do
  case $1 in
    --base) base=$2; shift ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) repo=$1 ;;
  esac
  shift
done
cd "$repo" || exit 2
git rev-parse -q --verify "$base^{commit}" >/dev/null || { echo "base $base not found; fetch first" >&2; exit 2; }
main=$(git rev-parse --show-toplevel)
merge_tree=1
git merge-tree --write-tree HEAD HEAD >/dev/null 2>&1 || { merge_tree=0; echo "note: git < 2.38, skipping BASE/PAIR merge checks" >&2; }

found=0
say() { echo "$*"; found=1; }
names=() heads=() files=()
while IFS=$'\t' read -r wt branch; do
  [ "$wt" = "$main" ] && continue
  [ -d "$wt" ] || continue
  head=$(git -C "$wt" rev-parse HEAD)
  f=$( { git -C "$wt" diff --name-only "$base...HEAD"; git -C "$wt" status --porcelain | cut -c4- | sed 's/.* -> //'; } | sort -u)
  names+=("$branch") heads+=("$head") files+=("$f")
  if [ "$merge_tree" = 1 ]; then
    out=$(git merge-tree --write-tree --name-only --no-messages "$base" "$head")
    [ $? = 1 ] && say "BASE     $branch conflicts with $base in: $(tail -n +2 <<<"$out" | tr '\n' ' ')"
  fi
  owns="$(git -C "$wt" rev-parse --absolute-git-dir)/agent/owns"
  if [ -s "$owns" ] && [ -n "$f" ]; then
    read -ra globs < "$owns"
    while read -r x; do
      ok=0; for g in "${globs[@]}"; do [[ $x == $g ]] && { ok=1; break; }; done
      [ "$ok" = 0 ] && say "OWNS     $branch changed $x (owns: ${globs[*]})"
    done <<<"$f"
  fi
done < <(git worktree list --porcelain | awk '/^worktree /{p=substr($0,10)} /^branch /{print p "\t" substr($0,19)}')

n=${#names[@]}
for ((i = 0; i < n; i++)); do
  for ((j = i + 1; j < n; j++)); do
    if [ "$merge_tree" = 1 ]; then
      out=$(git merge-tree --write-tree --name-only --no-messages "${heads[i]}" "${heads[j]}")
      [ $? = 1 ] && say "PAIR     ${names[i]} x ${names[j]} conflict in: $(tail -n +2 <<<"$out" | tr '\n' ' ')"
    fi
    both=$(comm -12 <(printf '%s\n' "${files[i]}" | sed '/^$/d') <(printf '%s\n' "${files[j]}" | sed '/^$/d'))
    [ -n "$both" ] && say "OVERLAP  ${names[i]} x ${names[j]}: $(tr '\n' ' ' <<<"$both")"
  done
done
[ "$found" = 0 ] && echo "no conflicts or overlaps across $n agent worktree(s)"
[ "$found" = 0 ]
