# agent-supervisor

A Claude Code skill for running a software project with **Claude as the supervisor** and **other coding agents as workers**. The workers can be Kiro, Codex, headless Claude Code, or any CLI agent (mixed in one run), each running in its own git worktree.

It was distilled from one long session that built a production Android app from scratch. That session used about 15 parallel worker agents across two waves, a toolchain upgrade, two UI redesign batches and device testing on real phones. Every rule in it is there because skipping it once cost real time.

## What it teaches Claude
- **Orchestrator-worker loop:** plan, brief, route a model, launch with scoped permissions, watch, check the report, detect conflicts, verify once, and retry, escalate or take over only when needed.
- **Adaptive planning:** a run plan that triages each task by complexity, risk, modules and dependencies, then decides who does it, the tier, the profile, the wave and the approvals needed.
- **Isolation:** one worktree and branch per agent, split by file ownership (declared as path globs and checked).
- **Permission profiles:** `readonly`, `test`, `device`, `edit` (default) or `full` per worker, translated to each CLI's flags (Codex's OS sandbox, Claude Code's tool rules, Kiro's tool trust), with a push guard, credential removal from the worker's environment, and an approval gate for production, destructive, credential and external actions.
- **Model routing:** the supervisor runs on an Opus-class model; each worker gets a light, mid or strong tier. Escalation follows the evidence: fix the cause and retry, step up one tier (`--escalate`), jump to strong for architectural failures (`--escalate-to strong`), take over, or ask the user.
- **Structured reports:** workers end with a fixed report block; `report.sh` checks every claimed commit, ownership, junk and secrets, and surfaces assumptions for review.
- **Budgets and cost:** a retry budget, a per-run timeout, and a per-worker ledger of time, model, cost and tokens.
- **Briefs:** one unit at a time (capture, fix, verify, commit), a commit required before the next unit, scoped tests only, and explicit safety rules.
- **Watching:** background launches that notify on exit, waiting on PIDs (not `pgrep -f`), reading status from the git log, and keeping an eye on machine memory.
- **Verify once:** CI on the combined PR is the single full build, then the owning agent is resumed to fix each failure group.
- **Session reuse:** resume instead of restarting, compact above about 40% context, and redirect at commit boundaries.
- **Risky changes:** toolchain upgrades in their own PR plus a device smoke test, the latest stable versions only, and cleaning junk out of unpushed history.
- **Device testing:** one agent per phone, `ANDROID_SERIAL`, foreground checks, screenshot size limits, and never typing credentials outside a verified sign-in screen.
- **Conflict detection:** `conflicts.sh` simulates merges between branches and against main, and flags files two agents both touched.
- **Cleanup:** worktree removal that refuses anything unmerged, dirty, in use, or holding ignored files that aren't build output.

## Install
```
/plugin marketplace add BHUPESH003/agent-supervisor
/plugin install agent-supervisor@agent-supervisor
```
Or copy `skills/agent-supervisor/` into `~/.claude/skills/` for a personal install.

Then say things like "spin up agents to build X", "run this migration with parallel agents", "check on the agents", "what have the agents cost so far", "escalate the payments agent", or "redirect the UI agent". You can also invoke it with `/agent-supervisor`.

## Contents
```
skills/agent-supervisor/
├── SKILL.md                      # the playbook
├── references/
│   ├── run-plan.md               # triage and per-task decisions: who, tier, profile, wave, approvals
│   ├── brief-template.md         # brief, report block, follow-up, CI-fix and escalation templates
│   ├── device-testing.md         # adb or browser testing hygiene
│   └── agent-clis.md             # Kiro, Claude Code, Codex, generic CLI specifics; profiles and model routing
└── scripts/
    ├── launch-agent.sh           # launch, resume, escalate or queue an agent; profiles, tiers, budgets, ledger
    ├── report.sh                 # check a worker's structured report against its branch
    ├── conflicts.sh              # merge simulation and overlap/ownership check across worktrees
    ├── status.sh                 # progress bars, tier, report status; --ledger for time and cost
    └── cleanup-worktrees.sh      # dry-run-first worktree cleanup
```

## Requirements
- git, and bash on Linux or macOS. The cleanup script's in-use check needs Linux `/proc` and is skipped elsewhere.
- One headless coding agent CLI.
- git 2.38+ for the merge checks in `conflicts.sh` (overlap checks work on older git). `timeout`/`gtimeout` for `AGENT_TIMEOUT`, `python3` to read Claude Code's cost output, `lsof` for the running/idle view.

## Design notes
- **Orchestrator-worker, plus an engineering workflow.** Anthropic's orchestrator-worker pattern describes how a lead agent decomposes work, delegates it and synthesises the results. This skill uses that shape and adds what running real coding agents on a real repo needs around it: git isolation, agent lifecycle (launch, resume, compact, redirect), model routing and escalation, permissions, session continuity, CI ownership, device testing and cleanup.
- **No orchestration framework** (LangGraph, CrewAI, ...). The workers are coding-agent CLIs, isolation is git worktrees, and the shared state is commits, diffs, report files and logs, which git and a few shell scripts already handle.
- **Worktrees are for collisions, not security.** The permission profiles and, better, an OS sandbox (Codex's, Claude Code's, a container) are what limit a worker.
- adb, only for device testing.

## License
MIT
