---
name: agent-supervisor
description: Run a software project with Claude as the supervisor and other coding agents as workers (the orchestrator-worker pattern). The workers can be Kiro, Claude subagents, Codex or any headless coding CLI, running in parallel git worktrees with scoped permissions and a model tier per task, while Claude plans, briefs, routes models, watches, checks structured reports, detects integration conflicts, escalates only when needed, and opens PRs. Use this skill whenever the user wants to "spin up agents", "run this with agents", "parallelize the work", "fan out", or have agents build a feature, app, migration, refactor, UI redesign, upgrade or device test, even if they don't say "supervisor". It is also for supervising long-running agents: checking on them, their cost, redirecting, escalating or resuming them, fixing CI after them, or cleaning up their worktrees.
---

# Agent supervisor

You are the **supervisor** (the orchestrator). Worker agents write the code. You plan, write briefs, route each task to a model, launch and watch the workers, check their reports against the evidence, review diffs, push, and open PRs. The user merges. This split keeps your context free for judgment calls, and it keeps every change reviewable as a PR.

The loop, per task: **plan → brief → route a model → launch with a permission profile → watch → check the report → detect conflicts → verify once in CI → retry, escalate or take over only when needed.**

This playbook comes from building a production Android app from scratch with about 15 parallel worker agents. Each rule below exists because skipping it cost real time once. The reasons are given so you can apply them to situations the rules don't cover. It deliberately uses plain CLIs, git worktrees and shell scripts rather than an orchestration framework: the state you need (commits, diffs, reports, logs) already lives in git and files.

## Delegate only what earns it

Every worker costs a brief, a launch, a review and a fresh context. For small work that overhead is bigger than the work, so the default is: **you do basic tasks yourself, and delegate the complex ones.**

Before delegating, run through this in order:
1. **Is a worker already on this context?** Check the running agents (`scripts/status.sh`) and the worktrees. If one owns the same files, module or feature, **send the task to it** (resume at its next commit boundary, section 6). It already has the context, so it is the cheapest and most accurate choice, even for a small task.
   **A task that spans several modules (2, 3, n) gets split by who holds the context.** Cut it into one piece per module. Give each piece to the running worker that already knows that module, and only that piece, so no worker spends time learning a module it doesn't own. A piece nobody has context on goes through steps 2 and 3 below (you, or one new agent). Pieces that must meet, such as an interface between modules, get one owner: the worker holding the most of it, or you if it's a small glue change after the pieces land. Sequence dependent pieces at commit boundaries (section 6), and run independent ones in parallel. If one worker holds all the modules involved, it takes the whole task.
2. **Is the task basic?** Examples: a one-file fix, a rename, a config or doc edit, a quick lookup, applying a known review comment, a command you can run now. Do it yourself, in your own checkout or the relevant worktree when no worker is running there. Don't brief a new agent for it.
3. **Otherwise delegate** (new agent, own worktree) when the work is any of: multi-file or multi-unit, long-running, needs its own build and test loop, parallelizable with other work, or would flood your context with logs and diffs.
4. **Never edit in a worktree where a worker is running.** Queue the change for that worker instead, or wait for it to finish. Two writers in one folder is the collision section 1 warns about.

When in doubt, a task that takes you under about five minutes and touches no running worker's files is yours.

## 1. Before launching anything

- **Use one git worktree and one branch per agent.** Run `git worktree add -b <branch> ../<repo>-<area> origin/main`. Agents that share a folder overwrite each other's files and their build outputs collide. Copy in any untracked config the build needs, such as `google-services.json` or `.env.local`, and never commit it.
- **Split the work by ownership, not by layer.** Each agent should own a set of files that no other agent touches. Write the ownership down as path globs and pass it at launch (`AGENT_OWNS="app/feature/login/* docs/login.md"`); `report.sh` and `conflicts.sh` then flag edits outside it. Shared files (routing, the design system, version catalogs) belong to one agent or to a small integration step afterwards.
- **Check that the agent CLI works headless** with a one-line prompt before you launch ten agents. See `references/agent-clis.md` for Kiro, Claude Code and generic CLIs.
- **Look up the latest stable versions** of any toolchain or dependency an agent will add (the registry or the release page). Versions from model memory are often a year old. In our project nobody checked, and the user rightly asked why a brand-new project used outdated versions.

## 2. Give each worker the least permission that works

Workers run unattended, so their permissions are the real safety boundary; the brief's rules are the second line. `launch-agent.sh` takes `AGENT_PROFILE`:

| Profile | For | What the worker may do |
|---|---|---|
| `readonly` | reviews, research, CI log triage, device test reports | read files, read-only git; extra commands only via `AGENT_ALLOW` |
| `edit` (default) | ordinary implementation | edit files in its worktree, `git add`/`commit`, and the build/test commands you list in `AGENT_ALLOW` (e.g. `"npm test,./gradlew :app:testDebugUnitTest,adb"`); no push, `curl`, `rm -rf`, `git reset --hard`/`clean`/`config` |
| `full` | only inside a disposable sandbox or container, and only when the user agrees | everything except the push and destructive-git deny list |

- **Every profile blocks pushes.** The launcher points each remote's push URL at a dead path for the worker's git (lift it with `AGENT_ALLOW_PUSH=1` only if the user asks). You push after review.
- **List the exact build and test commands** in `AGENT_ALLOW` rather than reaching for `full`. A worker denied a command reports it as a blocker; add it and resume.
- **Kiro's shell trust is all-or-nothing** from the command line; for command-level allow/deny lists use a Kiro agent config (`AGENT_KIRO_AGENT`). Custom CLIs get no profile: put their own approval flags in `AGENT_CMD`. See `references/agent-clis.md`.
- Keep production credentials out of the worker's environment. Pass staging or sandbox ones only.

## 3. Write the brief

Use `references/brief-template.md`. The parts that matter most:

1. **Work one unit at a time.** For each screen, endpoint or module: capture it, fix it, verify it, commit it, then move on. Require the first commit before the agent looks at the second unit. If you don't, agents spend their first half hour surveying everything (screenshotting every screen, reading every file) and land nothing. The user noticed this and objected.
2. **Run only scoped tests.** The agent runs the touched module's tests, never the full build and lint. CI does that once (see section 5).
3. **Spell out safety.** Name the environment it may touch (staging, a sandbox). List what it must never do (prod calls, sending messages or payments, printing secrets, pushing). Say who runs database scripts. Agents follow explicit rules well and invent their own badly.
4. **Set the commit rules.** The agent commits per unit with the repo's git identity, never passes `-c user.*`, and never pushes; you push after review. It checks `git status` before every commit so build junk (`bin/`, screenshots) doesn't slip in.
5. **Require the structured completion report** from the template: a block between `=== AGENT REPORT ===` and `=== END REPORT ===` with `status` (done, partial, blocked, failed), one `unit:` line per unit with its commit, the tests run, what's unverified, the assumptions it made, anything risky, blockers, and whether it thinks it needs escalation. The launcher extracts it and `report.sh` checks it. Free-text reports can't be checked; this one can.

## 4. Route models: supervisor and workers

Routing is explicit, and decided by you per worker when you write its brief.

- **The supervisor (you) stays on the strongest model available.** Planning, splitting, routing, reviewing diffs and reports, and deciding when to escalate are the judgment calls the whole run depends on. Don't hand them to a light worker.
- **Each worker gets a tier**, the lightest that can do its unit well. Launch with `AGENT_TIER=light|mid|strong`; the launcher maps the tier to the CLI's model and remembers it per worktree. Claude Code has a built-in mapping (haiku, sonnet, opus); for other CLIs set `AGENT_MODEL_LIGHT/MID/STRONG` or a `models.conf` (see `references/agent-clis.md`). `AGENT_MODEL` overrides the tier for a one-off.

| Work | Tier |
|---|---|
| Mechanical and well-specified: renames, formatting, lint or type fixes, dependency bumps, boilerplate, config edits, docs, simple tests, cleanup, CI log triage | **Light** (Haiku-class, or the CLI's cheapest coding model) |
| Ordinary feature work: a screen, endpoint or module against a clear spec or reference, tests for it, fixing a CI failure with a known cause | **Mid** (Sonnet-class). This is the usual default for implementation |
| Ambiguous or cross-cutting: architecture, tricky debugging, concurrency, security or payment paths, large refactors, migrations, anything where a wrong guess is expensive to undo | **Strong** (Opus-class) |

- **Judge the unit, not the project.** One project usually has all three tiers. Give the design-heavy agent a strong model and the cleanup agent a light one.
- **Don't go light on risky work to save credits.** Money, auth, data migrations and toolchain upgrades get the strong tier from the start.
- **A precise brief lets a lighter model succeed.** If you can write exact steps and file paths, drop a tier.
- **Ask the user when it matters.** If the user hasn't named a worker agent (Kiro, Codex, Claude, ...) or model, and the choice isn't obvious from the project or the CLIs installed, ask with the question tool (AskUserQuestion in Claude Code) before launching. Offer 2-4 options, put your recommendation first marked "(Recommended)", and say the cost or speed trade-off in each description. Also ask when a unit sits on the border between tiers, or when the strong tier would cost noticeably more. Use one question for the agent CLI and one for the model tier; batch them in a single call. Don't ask when the user already decided, when only one CLI is available, or for clear-cut light or mid work: pick the default and say so.
- **Say what you chose.** Tell the user the tier and model per agent and why, in one line each, so they can override it.

### Escalate only when necessary

Start light where a unit is cheap to redo, and move up only on evidence. When a run ends without a verified `done`, take the first step that fits:

1. **Retry on the same tier** when the cause was outside the model: a missing permission (add it to `AGENT_ALLOW`), a vague brief (sharpen it), a flaky device or network, or a timeout on a unit that was too big (split it). Resume with the fix.
2. **Escalate one tier** (`launch-agent.sh ... --resume --escalate`) when the work itself beat the model: the same unit failed twice, the report admits it's stuck or asks for escalation, the diff shows it misunderstood the design, or the review found a wrong approach rather than a slip. The session keeps its context; only the model changes, at a unit boundary.
3. **Take it over or split it** when the strong tier also fails (the launcher refuses a fourth step with `ESCALATION_EXHAUSTED`), or when the fix is small enough to be faster yourself.
4. **Ask the user** when the blocker is a decision, access or credentials only they have, or when the retry budget is spent and you can't tell why.

Never escalate on a hunch, and never retry blindly. Record why in your status update.

### Budgets

- **Retry budget.** `AGENT_MAX_RETRIES` (default 3) caps consecutive runs of one worker that end without a verified `done`. When it's spent the launcher exits 4 with `BUDGET_SPENT`: stop and work through the ladder above rather than raising the number.
- **Time budget.** Set `AGENT_TIMEOUT` (e.g. `90m`) for each run, roughly two to three times your per-unit estimate times the units. A timeout (exit 124) usually means the unit is too big or the agent is looping: read the log tail before resuming.
- **Cost.** Each run is logged with its time, model and, where the CLI reports it, cost and tokens (Claude Code's JSON output; Kiro's `/usage`). `scripts/status.sh --ledger` totals them per worker. Mention spend in status answers when it's notable, and ask the user before a run that would clearly exceed what they've spent so far.

## 5. Launch, watch, check, verify

### Launch and watch
- **Run each agent as a background command** that writes to a log file and prints a done line, so you get a notification when it ends. `scripts/launch-agent.sh` does this. Don't poll in a loop; wait for the notification.
- **Wait on a process ID, not a pattern.** `pgrep -f "<pattern>"` matches the watcher's own shell, because the pattern appears in its command line. We hit this twice: one watcher never fired, and a kill loop killed its own shell. Capture the PID (`$!`, or `ps -eo pid,args | awk '/kiro-cli chat/ && !/awk/'`) and wait with `while kill -0 $PID; do sleep 30; done`.
- **Give the user a live view.** Launch with `AGENT_UNITS=<n>` set, then `scripts/status.sh` prints one line per worktree: progress bar (units committed / expected), running or idle, tier, last report status, retries and uncommitted files. Tell the user they can run `watch -n 10 <path>/scripts/status.sh` in a spare terminal from the main worktree. Run it yourself for status answers too.
- **To check status**, look at `git log origin/main..HEAD` in the agent's worktree (commits landed), `git status` (work in progress) and the tail of its log. Report in plain words: which unit it's on, what has landed, and a rough ETA from the time per unit so far.
- **Watch the machine.** Several Gradle, Kotlin or Node daemons from finished worktrees can eat most of the RAM, and the harness may then reap your background watchers. Kill idle daemons from older toolchain versions and leave the ones in use.

### Check the report against the evidence
When a worker exits, the launcher prints `AGENT_EXIT`, the report status, time, cost and tier, the commits it landed, and the output of `scripts/report.sh`. Treat the report as claims to verify, not facts:
- `CHECK` lines are mismatches: a unit marked done without a commit, a commit hash that doesn't exist or isn't on the branch, no report at all, uncommitted work left behind with status done, junk or secrets in the commits, or files changed outside the agent's ownership. Resolve each before pushing.
- `REVIEW` lines are things you must judge: assumptions it made, what it couldn't verify, anything risky, commits it didn't mention, an escalation request. Accept, correct (resume with the correction), or put them in the PR description as unverified.
- Then read the diff yourself for scope, secrets and junk. That review is cheap and it's your job; full builds are CI's job.

### Detect integration conflicts early
Parallel workers can each be right and still collide. Run `scripts/conflicts.sh` from the main checkout after each wave lands and before you combine branches. It reports `BASE` (a branch no longer merges into main), `PAIR` (two branches conflict textually), `OVERLAP` (a file touched by two agents, even if git merges it: check it by hand for a semantic clash) and `OWNS` (edits outside declared ownership). Give a conflict to the agent that owns the file, or to whichever holds more of it, as one unit; resolve tiny ones yourself. Re-split ownership if the same files keep overlapping.

### Verify once, then fix
Don't let every agent run full builds, and don't re-run them yourself per PR. Merge the finished branches into one PR, or push each one, and let **CI be the single verifier**. Group the CI failures by area, then resume the agent that owns each area to fix them. The user pushed back hard on duplicated verification: "merge them all and verify at once and then spawn separate agents for fix".

## 6. Reuse agents and keep their context healthy

- **Resume, don't restart.** A follow-up such as fixing CI, the next batch or a redirect goes to the session that already has the context (`--resume` in the same folder). A cold agent re-reads the codebase at full cost. Resumed sessions took minutes and few credits; fresh ones took far longer.
- **Compact above roughly 40% context.** Check the agent's context use before resuming it with a big task, and compact first if it's high. `launch-agent.sh --resume --compact-above 40` does this check and the compact for you (any CLI that can report context use; see `references/agent-clis.md`). Compacting also removes poison from the history. For example, an oversized image in the history makes every later request fail. Delete the file, compact, then resume.
- **Redirect at a commit boundary.** You can't message a headless agent mid-run. To change its direction, wait until its next commit lands, kill it, and resume the same session with the new instruction. A background script can do this: wait for the commit count to rise, then kill and resume. Write lasting rules into the project's agent steering or rules file too, so future sessions pick them up.
- **Keep one session per worktree folder.** Resume usually picks the most recent session in a folder. Run one-off agents, such as a device tester, in a different folder so they don't hijack the long-lived agent's session.

## 7. Risky changes get their own PR

- **Toolchain and major library upgrades** go in a separate PR from code cleanup, and are merged only after CI plus an on-device or staging smoke test. If an agent mixes them, split its commits: cherry-pick the upgrade commits onto a fresh branch from main and resolve conflicts there.
- **Rebase finished work onto current main yourself.** Other PRs will have landed meanwhile (`conflicts.sh` shows these as `BASE`). Expect import-path and API changes in files the agent never saw, and grep for the old API across the whole tree after the cherry-pick.
- **Clean unpushed history yourself.** If an agent committed junk (build output, screenshots), remove it from that commit before pushing. Check out that commit detached, `git rm --cached`, amend, then cherry-pick the rest of the branch on top. Afterwards, confirm that the only difference from the agent's tip is the junk.

## 8. Device and app testing with agents

Agents can drive a real phone over adb, or a browser, and take screenshots to compare the app with a reference design. This works well, but needs the device hygiene rules in `references/device-testing.md`. The short version:
- Only one agent uses a device at a time, so queue the device users.
- Pin the device with `ANDROID_SERIAL`.
- Keep the app in the foreground.
- Skip screenshots over 2 MB.
- Never type credentials anywhere except a verified sign-in screen.
- Add `adb` to `AGENT_ALLOW` for the edit profile, or use `readonly` plus `AGENT_ALLOW=adb` for a test-only run.

## 9. Cleanup

Remove worktrees only when **no agent is running in them**. We once deleted a folder from under a running test agent and it crashed. Use `scripts/cleanup-worktrees.sh`. It's a dry run by default. It keeps any worktree whose branch isn't merged into origin/main (or whose commits aren't already there), that has uncommitted or untracked files, that has **ignored files other than build output** (removal would silently delete an agent's edited `.env`, local database or test report), whose local config differs from the main checkout's copy, or that a process is using. It refuses to run if the base branch doesn't resolve. Give the user the command to run; deleting is their call. After they've looked at the ignored files it lists, `--allow-ignored` lets them go.

## Working with the user

- **The user merges.** You push branches and open PRs with clear descriptions: what changed, what wasn't verified, the assumptions workers made, and departures from spec. Don't merge unless they ask.
- **Confirm before outward-facing or destructive actions:** public repos, deleting branches, mutating live data, publishing, the `full` permission profile.
- **Status answers** come first, in plain words: what's running, what landed, what's next, the ETA, and spend if notable. Then any decision you need from them, such as an escalation past the strong tier.
- **When an agent did something surprising**, tell the user plainly. Examples: it typed a password somewhere odd, logged an account out, touched data, or its report claimed work that isn't on the branch. Finding out later is worse.
