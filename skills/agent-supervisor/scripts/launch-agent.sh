#!/usr/bin/env bash
# Launch (or resume) a headless worker agent in its worktree. Meant to run as a background
# command, so the supervisor is notified when it exits.
#
#   launch-agent.sh <worktree> <brief-file> <log-file> [options]
#
#   --resume           continue the latest session in <worktree> instead of starting a new one
#   --escalate         with --resume: move the worker one model tier up (light -> mid -> strong).
#                      At strong it refuses (exit 3): take the unit over, split it, or ask the user.
#   --escalate-to T    with --resume: jump straight to tier T (e.g. strong for an architectural or
#                      ambiguous failure). T must be above the current tier.
#   --after-pid PID    wait for PID to exit first (queue agents that share a device)
#   --compact          compact the session before sending the brief (with --resume)
#   --compact-above N  with --resume: read the session's context use and compact only if it is
#                      over N percent (40 is the playbook's threshold). Needs a CLI that reports it.
#
# Environment (all optional except where noted):
#   AGENT_CLI        kiro (default) | claude | codex | custom (then AGENT_CMD etc., see references/agent-clis.md).
#                    Workers in one run may use different CLIs.
#   AGENT_PROFILE    permission profile: readonly | test | device | edit (default) | full. See SKILL.md section 2.
#   AGENT_ALLOW      extra commands the worker may run, comma-separated,
#                    e.g. "npm test,./gradlew :app:testDebugUnitTest"
#   AGENT_READ_DIRS  extra directories (absolute) the worker may read, e.g. a reference web app checkout
#   AGENT_KEEP_ENV   extra environment variable names to keep (credential-looking ones are removed)
#   AGENT_TIER       light | mid | strong. Picks the model from the routing table; remembered per worktree.
#   AGENT_MODEL      explicit model name; overrides the tier's model (ignored with --escalate)
#   AGENT_MODEL_LIGHT / AGENT_MODEL_MID / AGENT_MODEL_STRONG   per-tier model names, else read from
#                    $AGENT_MODELS_FILE (default ~/.config/agent-supervisor/models.conf), lines "<cli> <tier> <model>"
#   AGENT_UNITS      number of units in the brief (status.sh progress bar)
#   AGENT_OWNS       space-separated path globs this agent owns, e.g. "app/feature/login/* docs/login.md"
#                    (report.sh and conflicts.sh flag edits outside them)
#   AGENT_MAX_RETRIES  consecutive runs that may end without a "done" report, default 3. Then exit 4.
#   AGENT_TIMEOUT    wall-clock limit per run, e.g. 90m (uses timeout or gtimeout). Exit 124 = timed out.
#   AGENT_ALLOW_PUSH=1  lift the push guard (normally every remote's push URL is blocked for the worker)
#
# Per-worktree state lives in <git-dir>/agent/ (never committed): tier, model, profile, units, owns,
# retries, report.txt and ledger.tsv (one line per run: time, model, duration, exit, commits, cost).
# After the agent exits, the script prints its exit code, the commits it landed on top of origin/main,
# and the report check from report.sh.
set -uo pipefail

wt=$1 brief=$2 log=$3; shift 3
resume=0 escalate=0 escalate_to="" after="" compact=0 above=""
while [ $# -gt 0 ]; do
  case $1 in
    --resume) resume=1 ;;
    --escalate) escalate=1 ;;
    --escalate-to) escalate=1; escalate_to=$2; shift ;;
    --after-pid) after=$2; shift ;;
    --compact) compact=1 ;;
    --compact-above) above=$2; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done
[ "$escalate" = 1 ] && [ "$resume" = 0 ] && { echo "--escalate needs --resume" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
log=$(cd "$(dirname "$log")" && pwd)/$(basename "$log")
brief=$(cd "$(dirname "$brief")" && pwd)/$(basename "$brief")

# Wait on the PID, not a pgrep pattern: pgrep -f matches this script's own command line.
if [ -n "$after" ]; then while kill -0 "$after" 2>/dev/null; do sleep 30; done; fi

cd "$wt" || { echo "no worktree $wt" >&2; exit 1; }
state=$(git rev-parse --absolute-git-dir)/agent
mkdir -p "$state"
cli=${AGENT_CLI:-kiro}
profile=${AGENT_PROFILE:-$(cat "$state/profile" 2>/dev/null || echo edit)}
[ -n "${AGENT_UNITS:-}" ] && echo "$AGENT_UNITS" > "$state/units"
[ -n "${AGENT_OWNS:-}" ] && echo "$AGENT_OWNS" > "$state/owns"
prompt=$(cat "$brief")

# --- Retry budget: consecutive runs without a "done" report. --------------------------------
retries=$(cat "$state/retries" 2>/dev/null || echo 0)
max_retries=${AGENT_MAX_RETRIES:-3}
if [ "$retries" -ge "$max_retries" ]; then
  echo "BUDGET_SPENT: $retries runs in a row ended without a done report (AGENT_MAX_RETRIES=$max_retries)."
  echo "Don't retry blindly: escalate the tier, split the unit, take it over, or ask the user."
  echo "To give it another run anyway: AGENT_MAX_RETRIES=$((max_retries + 1)) or rm $state/retries"
  exit 4
fi

# --- Model routing: tier -> model, with one-step escalation. ---------------------------------
tier=${AGENT_TIER:-$(cat "$state/tier" 2>/dev/null)}
rank() { case $1 in light) echo 1 ;; mid) echo 2 ;; strong) echo 3 ;; *) echo 0 ;; esac; }
if [ "$escalate" = 1 ]; then
  from=$tier
  [ "$(rank "$from")" = 0 ] && { echo "no tier recorded for $wt; set AGENT_TIER" >&2; exit 2; }
  if [ -n "$escalate_to" ]; then
    [ "$(rank "$escalate_to")" -gt "$(rank "$from")" ] \
      || { echo "--escalate-to $escalate_to is not above the current tier $from" >&2; exit 2; }
    tier=$escalate_to
  else
    case $from in
      light) tier=mid ;;
      mid) tier=strong ;;
      strong) echo "ESCALATION_EXHAUSTED: already on the strong tier. Take the unit over, split it, or ask the user."; exit 3 ;;
    esac
  fi
  unset AGENT_MODEL
  echo "escalating from tier $from to $tier"
  printf '%s\t%s\t%s\n' "$(date -u +%FT%TZ)" "$from" "$tier" >> "$state/escalations"
fi
case ${tier:-} in ""|light|mid|strong) ;; *) echo "AGENT_TIER must be light, mid or strong" >&2; exit 2 ;; esac
model=${AGENT_MODEL:-}
if [ -z "$model" ] && [ -n "$tier" ]; then
  var=AGENT_MODEL_$(tr '[:lower:]' '[:upper:]' <<<"$tier")
  model=${!var:-}
  conf=${AGENT_MODELS_FILE:-$HOME/.config/agent-supervisor/models.conf}
  [ -z "$model" ] && [ -f "$conf" ] && model=$(awk -v c="$cli" -v t="$tier" '$1==c && $2==t {print $3; exit}' "$conf")
  # Claude Code accepts stable aliases, so it has a built-in table; other CLIs need their own names.
  if [ -z "$model" ] && [ "$cli" = claude ]; then
    case $tier in light) model=haiku ;; mid) model=sonnet ;; strong) model=opus ;; esac
  fi
  [ -z "$model" ] && { echo "no model for tier $tier: set $var or add '$cli $tier <model>' to $conf" >&2; exit 2; }
fi
[ -n "$tier" ] && echo "$tier" > "$state/tier"
[ -n "$model" ] && echo "$model" > "$state/model"
echo "$profile" > "$state/profile"

# --- Per-CLI command and permission profile. -------------------------------------------------
# Profiles: readonly (read, read-only git), test (+ run the AGENT_ALLOW commands, no edits),
# device (test + non-destructive adb), edit (+ edit files in the worktree, git add/commit), full.
# Claude Code: anything not allowed is denied in -p mode, and deny rules beat allow rules.
case $profile in readonly|test|device|edit|full) ;; *) echo "AGENT_PROFILE must be readonly, test, device, edit or full" >&2; exit 2 ;; esac
allow=${AGENT_ALLOW:-}
[ "$profile" = device ] && allow="adb devices,adb shell uiautomator,adb pull /sdcard/ui.xml,adb shell input,adb exec-out screencap,adb shell screencap,adb logcat,adb shell dumpsys,adb shell monkey,adb shell am start,adb install,adb kill-server,adb start-server${allow:+,$allow}"
allow_bash() { local IFS=, c out=""; for c in $allow; do c=${c# }; [ -n "$c" ] && out+=",Bash($c:*)"; done; printf '%s' "$out"; }
read_dirs() { local d out=""; for d in ${AGENT_READ_DIRS:-}; do out+=",Read(/$d/**)"; done; printf '%s' "$out"; }
claude_read="Read(./**),Grep,Glob$(read_dirs)"
claude_git_read="Bash(git status:*),Bash(git diff:*),Bash(git log:*),Bash(git show:*)"
claude_secrets="Read(~/.ssh/**),Read(~/.aws/**),Read(~/.config/gh/**),Read(~/.config/gcloud/**),Read(~/.kube/**),Read(~/.docker/config.json),Read(~/.netrc),Read(~/.npmrc),Read(~/.git-credentials)"
claude_deny="$claude_secrets,Bash(git push:*),Bash(git reset --hard:*),Bash(git clean:*),Bash(git remote:*),Bash(git config:*),Bash(rm -rf:*),Bash(sudo:*)"
claude_net="Bash(curl:*),Bash(wget:*),Bash(ssh:*),Bash(scp:*)"
adb_deny="Bash(adb uninstall:*),Bash(adb shell pm clear:*),Bash(adb shell pm uninstall:*),Bash(adb shell rm:*),Bash(adb shell settings put:*),Bash(adb reboot:*),Bash(adb shell reboot:*),Bash(adb root:*),Bash(adb shell su:*)"
json_args=() usage_prompt="" resume_args=() resume_at=end
case $cli in
  kiro)
    cmd=(kiro-cli chat --no-interactive); resume_args=(--resume); ctx_prompt=/context; compact_prompt=/compact
    usage_prompt=/usage
    case $profile in
      readonly) cmd+=(--trust-tools=fs_read) ;;
      # execute_bash is all-or-nothing here; for command-level allow/deny lists use a Kiro agent config.
      test|device) cmd+=(--trust-tools=fs_read,execute_bash) ;;
      edit)     cmd+=(--trust-tools=fs_read,fs_write,execute_bash) ;;
      full)     cmd+=(--trust-all-tools) ;;
    esac
    [ -n "${AGENT_KIRO_AGENT:-}" ] && cmd+=(--agent "$AGENT_KIRO_AGENT") ;;
  claude)
    cmd=(claude -p); resume_args=(--continue); ctx_prompt=/context; compact_prompt=/compact
    json_args=(--output-format json)   # main run only: gives cost and token counts for the ledger
    for d in ${AGENT_READ_DIRS:-}; do cmd+=(--add-dir "$d"); done
    case $profile in
      readonly) cmd+=(--permission-mode default --allowedTools "$claude_read,$claude_git_read$(allow_bash)"
                      --disallowedTools "$claude_deny,$claude_net,Edit,Write") ;;
      test)     cmd+=(--permission-mode default --allowedTools "$claude_read,$claude_git_read$(allow_bash)"
                      --disallowedTools "$claude_deny,$claude_net,Edit,Write") ;;
      device)   cmd+=(--permission-mode default --allowedTools "$claude_read,$claude_git_read$(allow_bash)"
                      --disallowedTools "$claude_deny,$claude_net,$adb_deny,Edit,Write") ;;
      edit)     cmd+=(--permission-mode acceptEdits
                      --allowedTools "$claude_read,Edit(./**),Write(./**),$claude_git_read,Bash(git add:*),Bash(git commit:*)$(allow_bash)"
                      --disallowedTools "$claude_deny,$claude_net") ;;
      full)     cmd+=(--permission-mode bypassPermissions --disallowedTools "$claude_deny") ;;
    esac ;;
  codex)
    # Codex runs commands in an OS sandbox, a real boundary: read-only, or workspace-write (writes only
    # inside the worktree, no network by default). Check `codex exec --help` on your version.
    cmd=(codex exec); resume_args=(resume --last); resume_at=sub; ctx_prompt="" compact_prompt=""
    case $profile in
      readonly) cmd+=(--sandbox read-only) ;;
      # Tests write build output, so test/device need workspace-write; report.sh flags any edits.
      test|device|edit) cmd+=(--sandbox workspace-write) ;;
      full)     cmd+=(--sandbox danger-full-access) ;;
    esac ;;
  custom)
    read -ra cmd <<<"${AGENT_CMD:?set AGENT_CMD for AGENT_CLI=custom}"
    ctx_prompt=${AGENT_CTX_PROMPT:-}; compact_prompt=${AGENT_COMPACT_PROMPT:-}; usage_prompt=${AGENT_USAGE_PROMPT:-}
    echo "note: AGENT_CLI=custom applies no permission profile; put the CLI's own approval flags in AGENT_CMD" >&2 ;;
  *) echo "unknown AGENT_CLI=$cli" >&2; exit 2 ;;
esac
# AGENT_RESUME_FLAG overrides the preset's resume words (required for custom CLIs that can resume).
[ -n "${AGENT_RESUME_FLAG:-}" ] && read -ra resume_args <<<"$AGENT_RESUME_FLAG"

# Credentials stay with the supervisor: drop credential-looking variables from the worker's
# environment, except what its CLI needs to authenticate (and AGENT_KEEP_ENV). Only names are printed.
if [ "$profile" != full ]; then
  keep=" ${AGENT_KEEP_ENV:-} "
  [ -n "${CLAUDE_CODE_USE_BEDROCK:-}" ] && keep+=" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_BEARER_TOKEN_BEDROCK "
  dropped=""
  for v in $(compgen -e); do
    # The agent CLIs' own settings and logins (ANTHROPIC_*, CLAUDE_*, OPENAI_*, CODEX_*, KIRO_*) stay.
    case $v in GIT_CONFIG_*|AGENT_*|ANTHROPIC_*|CLAUDE_*|OPENAI_*|CODEX_*|KIRO_*|AMAZON_Q_*) continue ;; esac
    grep -qiE 'TOKEN|SECRET|PASSWORD|PASSWD|PRIVATE_KEY|ACCESS_KEY|API_KEY|CREDENTIAL|_PAT$|DATABASE_URL' <<<"$v" || continue
    case $keep in *" $v "*) continue ;; esac
    unset "$v"; dropped+="$v "
  done
  [ -n "$dropped" ] && echo "removed from the worker's environment: $dropped"
fi

# Push guard: point every remote's push URL at a dead path for the worker's git commands.
# A seatbelt against accidental pushes, not a sandbox: the supervisor pushes after review.
if [ "${AGENT_ALLOW_PUSH:-0}" != 1 ]; then
  n=0
  for r in $(git remote); do
    export "GIT_CONFIG_KEY_$n=remote.$r.pushurl" "GIT_CONFIG_VALUE_$n=/push-blocked-by-agent-supervisor"
    n=$((n + 1))
  done
  export GIT_CONFIG_COUNT=$n
fi

argv() { # argv <prompt> <resume 0|1> [extra args...]: the full command line, in the global array a
  local p=$1 r=$2; shift 2
  # resume_at=sub: resume is a subcommand placed after the first two words (codex exec resume --last ...).
  if [ "$r" = 1 ] && [ "$resume_at" = sub ] && [ ${#resume_args[@]} -gt 0 ]; then
    a=("${cmd[@]:0:2}" "${resume_args[@]}" "${cmd[@]:2}" "$@")
  else
    a=("${cmd[@]}" "$@")
  fi
  [ -n "$model" ] && a+=("${AGENT_MODEL_FLAG:---model}" "$model")
  [ "$r" = 1 ] && [ "$resume_at" = end ] && [ ${#resume_args[@]} -gt 0 ] && a+=("${resume_args[@]}")
  a+=("$p")
}
run() { argv "$1" "${2:-0}"; "${a[@]}"; }

# Context use of the latest session in this folder, as an integer percent (empty if unknown).
# Matches "Context window: N% used" or a "Tokens: ... (N%)" line.
ctx_pct() {
  [ -n "$ctx_prompt" ] || return
  run "$ctx_prompt" 1 2>&1 | sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' |
    sed -nE 's/.*Context window: *([0-9]+)%.*/\1/p; s/.*Tokens:.*\(([0-9]+)%\).*/\1/p' | head -1
}
if [ "$resume" = 1 ] && [ -n "$above" ]; then
  pct=$(ctx_pct)
  if [ -n "$pct" ] && [ "$pct" -gt "$above" ]; then compact=1; echo "context ${pct}% > ${above}%: compacting"; fi
fi
if [ "$compact" = 1 ] && [ -n "$compact_prompt" ]; then run "$compact_prompt" 1 > "$log.compact" 2>&1; fi

# --- Main run, with an optional wall-clock budget. -------------------------------------------
tmo=()
if [ -n "${AGENT_TIMEOUT:-}" ]; then
  t=$(command -v timeout || command -v gtimeout) && tmo=("$t" --kill-after=60 "$AGENT_TIMEOUT") \
    || echo "warning: no timeout/gtimeout; AGENT_TIMEOUT ignored" >&2
fi
before=$(git rev-list --count origin/main..HEAD 2>/dev/null || echo 0)
start=$(date +%s)
argv "$prompt" "$resume" ${json_args[@]+"${json_args[@]}"}
if [ ${#json_args[@]} -gt 0 ]; then ${tmo[@]+"${tmo[@]}"} "${a[@]}" > "$log.json" 2> "$log.stderr"
else ${tmo[@]+"${tmo[@]}"} "${a[@]}" > "$log" 2>&1; fi
code=$?
secs=$(( $(date +%s) - start ))

# Claude's JSON output: the readable answer goes to <log>, cost and tokens to the ledger.
cost="" tokens=""
if [ -f "$log.json" ] && [ ${#json_args[@]} -gt 0 ]; then
  if command -v python3 >/dev/null; then
    read -r cost tokens < <(python3 - "$log.json" "$log" <<'PY'
import json, sys
src, dst = sys.argv[1], sys.argv[2]
raw = open(src, encoding="utf-8", errors="replace").read()
try:
    d = json.loads(raw)
except ValueError:
    open(dst, "w").write(raw); print("- -"); sys.exit()
open(dst, "w").write(str(d.get("result", raw)) + "\n")
u = d.get("usage") or {}
tok = sum(v for k, v in u.items() if k.endswith("_tokens") and isinstance(v, int))
c = d.get("total_cost_usd")
print("%s %s" % ("%.4f" % c if isinstance(c, (int, float)) else "-", tok or "-"))
PY
)
  else
    cp "$log.json" "$log"
    cost=$(sed -nE 's/.*"total_cost_usd": *([0-9.]+).*/\1/p' "$log.json" | head -1)
  fi
  cat "$log.stderr" >> "$log" 2>/dev/null
fi
[ "$cost" = - ] && cost=""; [ "$tokens" = - ] && tokens=""
# CLIs without JSON output: ask the session for its usage and keep the first line that names a figure.
usage=""
if [ -z "$cost" ] && [ -n "$usage_prompt" ] && [ "$code" != 124 ]; then
  usage=$(run "$usage_prompt" 1 2>&1 | sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' |
    grep -iE 'credit|cost|token|\$[0-9]' | head -1 | tr -s ' \t' ' ' | cut -c1-80)
fi

# --- Report, budget bookkeeping, ledger. ------------------------------------------------------
"$here/report.sh" "$wt" --log "$log" > "$state/check.txt" 2>&1
checked=$?
status=$(sed -nE 's/^[> ]*status: *([a-z]+).*/\1/p' "$state/report.txt" 2>/dev/null | head -1)
[ "$code" = 124 ] && status=timeout
# Only a "done" whose claims check out resets the retry budget.
if [ "$status" = done ] && [ "$checked" = 0 ]; then echo 0 > "$state/retries"; else echo $((retries + 1)) > "$state/retries"; fi
after_n=$(git rev-list --count origin/main..HEAD 2>/dev/null || echo 0)
[ -f "$state/ledger.tsv" ] || printf 'start\tsecs\tcli\tprofile\ttier\tmodel\tmode\texit\tnew_commits\treport\tcost_usd\ttokens\tusage\n' > "$state/ledger.tsv"
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
  "$(date -u -d "@$start" +%FT%TZ 2>/dev/null || date -u -r "$start" +%FT%TZ)" "$secs" "$cli" "$profile" \
  "${tier:--}" "${model:--}" "$([ "$resume" = 1 ] && echo resume || echo new)" "$code" "$((after_n - before))" \
  "${status:-none}" "${cost:--}" "${tokens:--}" "${usage:--}" >> "$state/ledger.tsv"

echo "AGENT_EXIT=$code${status:+ REPORT=$status} TIME=$((secs / 60))m${cost:+ COST=\$$cost}${tier:+ TIER=$tier}"
[ "$code" = 124 ] && echo "timed out after ${AGENT_TIMEOUT}: resume with a narrower unit, or escalate"
git log --oneline origin/main..HEAD 2>/dev/null | head -30
git status --short | head -10
cat "$state/check.txt"
