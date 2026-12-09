#!/usr/bin/env bash
# Check a worker's structured completion report against the evidence in its worktree.
#
#   report.sh <worktree> [--log <log-file>] [--base origin/main]
#
# With --log, the last "=== AGENT REPORT ===" ... "=== END REPORT ===" block is extracted from the
# log (ANSI codes stripped) into <git-dir>/agent/report.txt; launch-agent.sh does this after each run.
# Then it checks the claims instead of trusting them:
#   - every unit reported done names a commit that exists and is on top of the base;
#   - commits the report doesn't mention, and uncommitted work left behind;
#   - files committed outside the agent's ownership (AGENT_OWNS) and junk or secrets in the commits;
#   - with a readonly, test or device profile, any edit to tracked files;
#   - assumptions, unverified items, risky actions and escalation requests, surfaced for your review;
#   - APPROVE lines: actions the worker needs the user to approve (it must not have taken them).
# Exit 0 when nothing needs a look, 1 when something does.
set -uo pipefail

wt=$1; shift
log="" base=origin/main
while [ $# -gt 0 ]; do
  case $1 in
    --log) log=$2; shift ;;
    --base) base=$2; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done
cd "$wt" || exit 2
state=$(git rev-parse --absolute-git-dir)/agent
mkdir -p "$state"
JUNK='(^|/)(build|bin|obj|out|dist|target|node_modules|\.gradle|__pycache__)/|\.(apk|aab|ipa|log|class|pyc)$|(^|/)(\.env(\..*)?|google-services\.json|GoogleService-Info\.plist|local\.properties|.*\.(pem|p12|jks|keystore))$'

if [ -n "$log" ]; then
  sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$log" | awk '
    /=== AGENT REPORT ===/ { buf = ""; on = 1 }
    on { buf = buf $0 "\n" }
    /=== END REPORT ===/ && on { on = 0; last = buf }
    END { printf "%s", last }' | sed -E 's/^[> ]+//' > "$state/report.txt"
fi

problems=0
flag() { echo "CHECK  $*"; problems=$((problems + 1)); }
note() { echo "REVIEW $*"; }
trim() { sed -E 's/^[[:space:]]+|[[:space:]]+$//g' <<<"$1"; }

if [ ! -s "$state/report.txt" ]; then
  flag "no structured report: read the log tail and treat the run as failed or partial"
else
  field() { sed -nE "s/^$1: *//p" "$state/report.txt"; }
  status=$(field status | head -1 | awk '{print $1}')
  case $status in
    done|partial|blocked|failed) echo "status: $status" ;;
    *) flag "report has no valid status line (done|partial|blocked|failed): '${status}'" ;;
  esac
  reported=""
  while IFS='|' read -r name ustatus sha rest; do
    name=$(trim "$name") ustatus=$(trim "$ustatus") sha=$(trim "$sha")
    echo "unit:   $name | $ustatus${sha:+ | $sha}"
    [ "$ustatus" = done ] || continue
    if [ -z "$sha" ] || [ "$sha" = - ]; then flag "unit '$name' reported done without a commit"; continue; fi
    full=$(git rev-parse -q --verify "$sha^{commit}" 2>/dev/null) \
      || { flag "unit '$name': commit $sha does not exist"; continue; }
    if ! git merge-base --is-ancestor "$full" HEAD || git merge-base --is-ancestor "$full" "$base" 2>/dev/null; then
      flag "unit '$name': commit $sha is not on this branch above $base"
    fi
    reported+="$full "
  done < <(field unit)
  for c in $(git rev-list "$base..HEAD" 2>/dev/null); do
    case " $reported" in *" $c "*) ;; *) note "commit not in the report: $(git log -1 --format='%h %s' "$c")" ;; esac
  done
  for k in assumptions unverified risky blockers escalate; do
    v=$(field "$k" | head -1)
    case $(tr '[:upper:]' '[:lower:]' <<<"$v") in ""|none|no|n/a|-) ;; *) note "$k: $v" ;; esac
  done
  # Actions the worker was not allowed to take and asks the user for (prod, destructive, credentials,
  # external side effects). Never grant these yourself: ask the user, then do it or relaunch one unit.
  v=$(field approval | head -1)
  case $(tr '[:upper:]' '[:lower:]' <<<"$v") in ""|none|no|n/a|-) ;; *) echo "APPROVE needs the user's approval: $v" ;; esac
  [ "$status" = done ] && [ -n "$(git status --porcelain)" ] && flag "status done, but uncommitted changes are left"
fi

changed=$(git diff --name-only "$base...HEAD" 2>/dev/null)
profile=$(cat "$state/profile" 2>/dev/null)
case $profile in
  readonly|test|device)
    edits=$(git status --porcelain --untracked-files=normal | grep -v '^??' | cut -c4- | head -5 | paste -sd' ' -)
    [ -n "$edits" ] && flag "profile $profile allows no edits, but files changed: $edits" ;;
esac
if [ -n "$changed" ]; then
  junk=$(grep -E "$JUNK" <<<"$changed" | head -5)
  [ -n "$junk" ] && flag "junk or secrets committed: $(tr '\n' ' ' <<<"$junk")"
  if [ -s "$state/owns" ]; then
    read -ra globs < "$state/owns"
    outside=""
    while read -r f; do
      ok=0; for g in "${globs[@]}"; do [[ $f == $g ]] && { ok=1; break; }; done
      [ "$ok" = 0 ] && outside+="$f "
    done <<<"$changed"
    [ -n "$outside" ] && flag "committed outside its ownership ($(cat "$state/owns")): $outside"
  fi
fi
[ "$problems" = 0 ] && echo "report check: claims match the branch" || echo "report check: $problems problem(s) to review"
[ "$problems" = 0 ]
