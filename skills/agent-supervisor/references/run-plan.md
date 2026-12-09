# Run plan

Write this before launching anything, keep it in your scratch folder (never in the repo), and update it as units land, fail or escalate. Show the user the table when the run has more than two workers, or when any row is strong-tier, `full`, or touches money, auth or data. It is how you make the delegation adaptive instead of fixed: every row is a decision you can defend.

## 1. Triage each task

For every task in the request, answer these four in one line each:

| Question | Look at | Drives |
|---|---|---|
| **Complexity**: how much reasoning? Mechanical, a clear spec, or ambiguous or cross-cutting? | the spec, how many decisions are open | tier |
| **Risk**: what does a wrong change cost? Cheap to redo, or money, auth, data, migrations, toolchain? | the paths touched, live systems involved | tier, profile, approvals |
| **Modules**: which files or modules does it touch, and does a running worker already own them? | `git diff`, the code layout, `status.sh` | who does it, ownership globs |
| **Dependencies**: what must land first? What does it block? | interfaces, shared files, migrations | wave, sequencing |

## 2. Decide per task

1. **Who:** an existing worker that owns the modules (resume it) → yourself if it's basic (under about five minutes, no running worker's files) → a new worker. See "Delegate only what earns it" in SKILL.md.
2. **Tier:** the lightest that can do it well; risky work starts strong. Easy to redo → start light and escalate on evidence.
3. **Profile:** the least that works. `readonly` for research and review, `test` for running tests and reporting, `device` for phone testing, `edit` for implementation, `full` only in a disposable sandbox with the user's agreement.
4. **CLI:** any installed CLI per worker; pick by strength and sandbox (Codex's sandbox is a real boundary; Claude Code has the finest tool rules; Kiro has steering files). Mixing CLIs in one run is fine.
5. **Wave:** independent tasks run in parallel in the same wave. A dependent task waits: for the prerequisite's commit (resume at a commit boundary), its merge (next wave from fresh main), or its PID (`--after-pid`, for a shared device).
6. **Budget:** retries (default 3) and a timeout of about two to three times the estimate.
7. **Approvals:** list anything that needs the user (prod, destructive, credentials, external side effects, `full`). Ask before the wave starts, not mid-run.

## 3. The table

```markdown
| # | Task / units | Owner (worktree) | CLI | Tier | Profile | AGENT_ALLOW | Owns (globs) | Wave | Depends on | Budget | Approvals |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 1 | Login screen (3 units) | repo-login (new) | kiro | mid | edit | ./gradlew :feature:login:test | feature/login/* | 1 | - | 3 tries, 90m | none |
| 2 | Payments refactor (2) | repo-pay (new) | claude | strong | edit | ./gradlew :feature:pay:test | feature/pay/* | 1 | - | 3, 120m | staging card only |
| 3 | Router entries for 1+2 | me | - | - | - | - | app/nav/* | 2 | 1, 2 merged | - | none |
| 4 | Device smoke test | repo-test (new) | claude | light | device | - | - | 2 | 3 merged | 2, 45m | test account |
```

## 4. Re-plan on evidence

After each worker exits, update its row from the launcher's output and `report.sh`:
- **done and checks pass:** mark it done and start the dependents.
- **not done:** follow the escalation ladder in SKILL.md (fix the cause and retry, escalate the tier, take over or split, ask the user). Record the reason in the row.
- **conflicts** from `conflicts.sh`: add a row for the resolution, owned by whoever holds the most of the file.
- **an APPROVE line:** ask the user; if approved, do it yourself or add a one-unit row with the wider profile.
