#!/usr/bin/env bash
# Progress bars for the worker agents, one line per worktree. Run it from the main worktree,
# or under `watch -n 10` for a live view:  watch -n 10 scripts/status.sh
#
#   status.sh [base-ref]           base-ref defaults to origin/main
#   status.sh --ledger [base-ref]  add per-worker totals: runs, time, cost and tokens from the ledger
#
# Progress = commits landed on top of base-ref / units expected. launch-agent.sh records the
# expected count when AGENT_UNITS is set. Without it you get the commit count and no bar.
# "running" means some process has the worktree as its working directory (needs lsof).
# tier/model, the last report status and the retry count come from <git-dir>/agent/.
ledger=0
[ "${1:-}" = --ledger ] && { ledger=1; shift; }
base=${1:-origin/main}
cwds=$(lsof -a -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')
main=$(git rev-parse --show-toplevel)

bar() { # bar <done> <total>
  local d=$1 t=$2 w=20 f i out=""
  [ "$d" -gt "$t" ] && d=$t
  f=$((d * w / t))
  for ((i = 0; i < w; i++)); do [ $i -lt $f ] && out+="█" || out+="░"; done
  printf '%s %d/%d' "$out" "$d" "$t"
}

git worktree list --porcelain | awk '/^worktree /{p=substr($0,10)} /^branch /{print p "\t" substr($0,19)}' |
while IFS=$'\t' read -r wt branch; do
  [ "$wt" = "$main" ] && continue
  s="$(git -C "$wt" rev-parse --absolute-git-dir)/agent"
  commits=$(git -C "$wt" rev-list --count "$base..HEAD" 2>/dev/null || echo 0)
  dirty=$(git -C "$wt" status --short | wc -l | tr -d ' ')
  total=$(cat "$s/units" 2>/dev/null)
  tier=$(cat "$s/tier" 2>/dev/null || echo -)
  report=$(sed -nE 's/^status: *([a-z]+).*/\1/p' "$s/report.txt" 2>/dev/null | head -1)
  retries=$(cat "$s/retries" 2>/dev/null || echo 0)
  if grep -qxF "$wt" <<<"$cwds"; then state="running"; else state="idle"; fi
  if [ -n "$total" ] && [ "$total" -gt 0 ] 2>/dev/null; then p=$(bar "$commits" "$total"); else p="$commits commits"; fi
  extra=""
  [ "$dirty" -gt 0 ] && extra+="  (+$dirty uncommitted)"
  [ -n "$report" ] && [ "$state" = idle ] && extra+="  report:$report"
  [ "$retries" -gt 0 ] 2>/dev/null && extra+="  retries:$retries"
  printf '%-28s %-8s %-7s %s%s\n' "$branch" "$state" "$tier" "$p" "$extra"
  if [ "$ledger" = 1 ] && [ -f "$s/ledger.tsv" ]; then
    awk -F'\t' 'NR > 1 { n++; t += $2; if ($11 != "-") c += $11; if ($12 != "-") k += $12; m = $6; u = $13 }
      END { if (n) printf "    %d run(s), %d min, model %s%s%s%s\n", n, t / 60, m,
              (c ? sprintf(", $%.2f", c) : ""), (k ? sprintf(", %d tokens", k) : ""), (u != "-" && !c ? ", last usage: " u : "") }' "$s/ledger.tsv"
  fi
done
