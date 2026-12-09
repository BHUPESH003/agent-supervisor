---
name: agent-supervisor
description: Run a software project with Claude as the supervisor and other coding agents as workers (the orchestrator-worker pattern). The workers can be Kiro, Claude subagents, Codex or any headless coding CLI, running in parallel git worktrees with scoped permissions and a model tier per task, while Claude plans, briefs, routes models, watches, checks structured reports, detects integration conflicts, escalates only when needed, and opens PRs. Use this skill whenever the user wants to "spin up agents", "run this with agents", "parallelize the work", "fan out", or have agents build a feature, app, migration, refactor, UI redesign, upgrade or device test, even if they don't say "supervisor". It is also for supervising long-running agents: checking on them, their cost, redirecting, escalating or resuming them, fixing CI after them, or cleaning up their worktrees.
---

# Agent supervisor

You are the **supervisor** (the orchestrator). Worker agents write the code. You plan, write briefs, route each task to a model, launch and watch the workers, check their reports against the evidence, review diffs, push, and open PRs. The user merges. This split keeps your context free for judgment calls, and it keeps every change reviewable as a PR.

The loop, per task: **plan → brief → route a model → launch with a permission profile → watch → check the report → detect conflicts → verify once in CI → retry, escalate or take over only when needed.**

Two roles, two kinds of model. You, the supervisor, need judgment: you stay on an Opus-class model for the whole run (section 4). Workers need execution: each gets the lightest tier its unit allows. Workers can be different CLIs in one run, for example Kiro on the frontend, Codex on the backend and Claude Code on tests.

This playbook comes from building a production Android app from scratch with about 15 parallel worker agents. Each rule below exists because skipping it cost real time once. The reasons are given so you can apply them to situations the rules don't cover. It deliberately uses plain CLIs, git worktrees and shell scripts rather than an orchestration framework: the state you need (commits, diffs, reports, logs) already lives in git and files.

## Plan the run adaptively

Don't assign workers the same way every time. Triage the request first, and write the result as a run plan (`references/run-plan.md`):
1. **Understand the request:** for each task, its complexity, its risk (what a wrong change costs), the modules it touches, and what it depends on.
2. **Decide whether delegating is worth it:** small tasks are yours, large ones go to workers (next section).
3. **Choose the model:** the tier from complexity and the cost of failure (section 4).
4. **Choose the parallelism:** independent tasks run in the same wave; dependent ones wait for their prerequisite's commit, merge or PID.
5. **Choose the permissions and budget** per worker (sections 2 and 4), and collect the approvals you'll need from the user before the wave starts.
6. **Evaluate and re-plan on evidence** after each worker exits: check its report, then mark it done, escalate, take it over, or add a row for a conflict.

Show the user the plan when it has more than two workers or any strong-tier, `full`, money, auth or data row.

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

Workers run unattended, so their permissions are a safety boundary; the brief's rules are the second line. A separate worktree is **not** a boundary: it keeps agents from colliding, but an agent with a shell can still read or write anything your user account can. `launch-agent.sh` takes `AGENT_PROFILE`:

| Profile | For | What the worker may do |
|---|---|---|
| `readonly` | research, code review, CI log triage | read files in the worktree (plus `AGENT_READ_DIRS`), read-only git |
| `test` | running tests and reporting, a testing worker that must not change code | `readonly` plus the commands in `AGENT_ALLOW`; no edits |
| `device` | driving a phone over adb (section 8) | `test` plus non-destructive adb (UI dump, tap, type, screenshot, logcat, install); uninstall, `pm clear`, `rm`, `settings put`, reboot and root are denied |
| `edit` (default) | ordinary implementation | `readonly` plus editing files in its worktree, `git add`/`commit` and the `AGENT_ALLOW` commands (e.g. `"npm test,./gradlew :app:testDebugUnitTest"`) |
| `full` | only in a disposable sandbox or container, and only when the user agrees | everything except the push, secret-file and destructive-git deny list |

What every profile except `full` also does:
- **Blocks pushes.** Each remote's push URL points at a dead path for the worker's git (`AGENT_ALLOW_PUSH=1` lifts it, only if the user asks). You push after review.
- **Keeps credentials with you.** Environment variables that look like credentials (`*TOKEN*`, `*SECRET*`, `*PASSWORD*`, `*API_KEY*`, `DATABASE_URL`, ...) are removed from the worker's environment; the agent CLIs' own login variables stay. The launcher prints the names it removed. Keep one on purpose with `AGENT_KEEP_ENV`, and only for staging or sandbox credentials.
- **Denies reads of secret folders** (`~/.ssh`, `~/.aws`, `~/.config/gh`, `~/.kube`, `~/.netrc`, ...) and network tools (`curl`, `wget`, `ssh`) for Claude Code workers.

How strong the boundary is depends on the CLI:

| CLI | Boundary | Notes |
|---|---|---|
| Codex | **OS sandbox**: `read-only` or `workspace-write` (writes only in the worktree, no network by default) | the strongest of the presets |
| Claude Code | tool rules: file reads and edits limited to the worktree, a command allowlist, deny rules | rules don't confine what an allowed command does (an `npm test` script can read anything); turn on Claude Code's sandbox or run in a container for an OS boundary |
| Kiro | tool trust: `fs_read`, `fs_write`, `execute_bash` | the shell is all-or-nothing from the command line; use a Kiro agent config (`AGENT_KIRO_AGENT`) for command allow/deny lists |
| custom | none applied | put the CLI's own sandbox or approval flags in `AGENT_CMD` |

When the worker touches anything that matters (a live backend, a real device with personal data, credentials), prefer Codex's sandbox, a container or a VM over tool rules alone.

### Approval gate
Some actions are never the worker's to take, whatever the profile: **production access, destructive operations (deletes, data migrations, force pushes), credentials, and external side effects** (sending messages, emails, payments, publishing). The brief tells the worker to stop and request them in the report's `approval:` field instead. `report.sh` prints them as `APPROVE` lines. Ask the user (AskUserQuestion when available), then either do the action yourself or relaunch that one unit with the narrowest wider profile; never widen a profile on a worker's say-so. Ask for approvals you can foresee before the wave starts, from the run plan.

- **List the exact build and test commands** in `AGENT_ALLOW` rather than reaching for `full`. A worker denied a command reports it as a blocker; add it and resume.
- `report.sh` flags any file edit made under `readonly`, `test` or `device`.

## 3. Write the brief

Use `references/brief-template.md`. The parts that matter most:

1. **Work one unit at a time.** For each screen, endpoint or module: capture it, fix it, verify it, commit it, then move on. Require the first commit before the agent looks at the second unit. If you don't, agents spend their first half hour surveying everything (screenshotting every screen, reading every file) and land nothing. The user noticed this and objected.
2. **Run only scoped tests.** The agent runs the touched module's tests, never the full build and lint. CI does that once (see section 5).
3. **Spell out safety.** Name the environment it may touch (staging, a sandbox). List what it must never do (prod calls, sending messages or payments, printing secrets, pushing). Say who runs database scripts. Agents follow explicit rules well and invent their own badly.
4. **Set the commit rules.** The agent commits per unit with the repo's git identity, never passes `-c user.*`, and never pushes; you push after review. It checks `git status` before every commit so build junk (`bin/`, screenshots) doesn't slip in.
5. **State its permissions and the approval rule.** Say what it may run, and that production, destructive, credential and external actions are requested in the report, never taken.
6. **Require the structured completion report** from the template: a block between `=== AGENT REPORT ===` and `=== END REPORT ===` with `status` (done, partial, blocked, failed), one `unit:` line per unit with its commit, the tests run, what's unverified, the assumptions it made, anything risky, blockers, actions needing approval, and whether it thinks it needs escalation. The launcher extracts it and `report.sh` checks it. Free-text reports can't be checked; this one can.

## 4. Route models: supervisor and workers

Routing is explicit, and decided by you per worker when you write its brief.

- **The supervisor (you) runs on an Opus-class model.** Planning, splitting, routing, reviewing diffs and reports, and deciding when to escalate are the judgment calls the whole run depends on, and a supervisor mistake is multiplied across every worker. If this session isn't on an Opus-class model, tell the user before planning a multi-worker run and suggest switching (`/model opus` in Claude Code); carry on only if they say so, and then keep strong-tier units for workers you supervise more closely. Don't hand supervision to a worker, however strong its model.
- **Supervisor and worker models are separate choices.** Your model never sets a worker's tier, and a worker's tier never changes yours. Record both in the run plan.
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

Escalation is a loop driven by evidence, not by a hunch:

1. **The worker gets a precise unit** and attempts it.
2. **You evaluate the evidence:** the launcher's exit line, the `report.sh` checks, the diff, the tests it ran. A run counts as done only when the report says `done` and the checks pass.
3. **If it wasn't done, name the cause**, then take the first step that fits:

| Cause | Evidence | Step |
|---|---|---|
| Outside the model: missing permission, vague brief, flaky device or network, unit too big | denied command in `blockers`, questions in `assumptions`, a timeout, adb drops | **Fix the cause and retry on the same tier**, in the same session: add to `AGENT_ALLOW`, sharpen or split the brief |
| The work beat the model: a slip or a local misunderstanding | the same unit failed twice, the report asks to escalate, review found a wrong approach on a well-specified unit | **Escalate one tier**: `launch-agent.sh ... --resume --escalate` |
| Architectural or ambiguous: the design is unclear, the failure crosses modules, or concurrency, security or data integrity is involved | the report's assumptions contradict each other or the spec, fixes keep moving the bug, `CHECK` lines show edits outside ownership | **Jump straight to strong**: `--resume --escalate-to strong`. Don't spend a run on mid |
| Strong also failed, or the fix is small | `ESCALATION_EXHAUSTED`, or a few lines you can see | **Take it over or split it** |
| A decision, access or credentials only the user has, or the budget is spent and you can't tell why | `approval:`, `BUDGET_SPENT` | **Ask the user** |

4. **Retry in the existing session** (`--resume`) so the worker keeps its context; only the model or the brief changes, at a unit boundary. Use the "Escalated or retried runs" follow-up in `references/brief-template.md` to say what went wrong and what changed.

Never retry the same unit with the same model and the same brief. Each escalation is logged in `<git-dir>/agent/escalations`; say why in your status update.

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
- `APPROVE` lines are actions the worker needs the user to approve; see the approval gate in section 2.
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
- Use the `device` profile for test-only runs. A worker that also fixes code needs `edit` plus the adb commands in `AGENT_ALLOW`.

## 9. Cleanup

Remove worktrees only when **no agent is running in them**. We once deleted a folder from under a running test agent and it crashed. Use `scripts/cleanup-worktrees.sh`. It's a dry run by default. It keeps any worktree whose branch isn't merged into origin/main (or whose commits aren't already there), that has uncommitted or untracked files, that has **ignored files other than build output** (removal would silently delete an agent's edited `.env`, local database or test report), whose local config differs from the main checkout's copy, or that a process is using. It refuses to run if the base branch doesn't resolve. Give the user the command to run; deleting is their call. After they've looked at the ignored files it lists, `--allow-ignored` lets them go.

## Working with the user

- **The user merges.** You push branches and open PRs with clear descriptions: what changed, what wasn't verified, the assumptions workers made, and departures from spec. Don't merge unless they ask.
- **Confirm before outward-facing or destructive actions:** public repos, deleting branches, mutating live data, publishing, the `full` permission profile, and every `APPROVE` line a worker raises.
- **Status answers** come first, in plain words: what's running, what landed, what's next, the ETA, and spend if notable. Then any decision you need from them, such as an escalation past the strong tier.
- **When an agent did something surprising**, tell the user plainly. Examples: it typed a password somewhere odd, logged an account out, touched data, or its report claimed work that isn't on the branch. Finding out later is worse.
