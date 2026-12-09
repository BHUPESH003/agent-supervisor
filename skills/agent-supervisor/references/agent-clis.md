# Worker agent CLIs

The supervisor pattern works with any coding agent that can run headless: it takes a prompt, works unattended with tool access, and exits. Pick one per project and smoke-test it first with a trivial prompt in a scratch folder.

## Kiro (`kiro-cli`)
- **Launch:** `kiro-cli chat --no-interactive --trust-tools=fs_read,fs_write,execute_bash --model <model> "<prompt>" > log 2>&1` (the launcher's `edit` profile; `readonly` trusts `fs_read` only; `full` is `--trust-all-tools`).
- **Command-level permissions:** `--trust-tools` can't restrict which shell commands run. For an allow/deny list (deny `git push`, `rm -rf`, `curl`), define a Kiro agent config with tool settings and pass `AGENT_KIRO_AGENT=<name>` (the launcher adds `--agent`). Check `kiro-cli chat --help` and the Kiro docs on your version for the exact fields.
- **Resume the latest session in the current folder:** add `--resume "<follow-up>"`. Sessions are keyed by folder, so `cd` into the worktree first. If that folder is deleted, the running agent crashes ("No such file or directory") and its session can't be resumed.
- **Context use:** `kiro-cli chat --no-interactive --resume "/context"` prints "Context window: N% used".
- **Compact:** `... --resume "/compact"` replaces the history with a summary, in about a minute.
- **Credits used:** `... --resume "/usage"`.
- **List sessions:** `kiro-cli chat --list-sessions`.
- Steering files in `.kiro/steering/*.md` with `inclusion: always` are loaded into every session. Put lasting project rules there, such as the current UI focus or creative licence.
- The log contains ANSI codes. Strip them before reading: `sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g'`. The final answer starts at the last line beginning with `> `.
- Steering files are loaded at session start. A rule added mid-run reaches the agent only on its next resume.

## Claude Code (`claude`)
- **Launch:** `claude -p "<prompt>"` with a permission profile, output redirected to a log. The launcher's profiles:
  - all but `full`: allow `Read(./**),Grep,Glob` plus `Read(//<dir>/**)` and `--add-dir` for each `AGENT_READ_DIRS`, read-only git, and `Bash(<cmd>:*)` per `AGENT_ALLOW`; deny reads of `~/.ssh`, `~/.aws`, `~/.config/gh` and other credential files, `git push`, `reset --hard`, `clean`, `remote`, `config`, `rm -rf`, `sudo`, `curl`, `wget`, `ssh`, `scp`;
  - `readonly` and `test`: also deny `Edit`, `Write`; `device`: also allow non-destructive adb and deny uninstall, `pm clear`, `rm`, `settings put`, reboot, root;
  - `edit`: `--permission-mode acceptEdits` and allow `Edit(./**)`, `Write(./**)`, `git add`, `git commit`;
  - `full`: `--permission-mode bypassPermissions` plus the secret-file and destructive-git deny list.
  In `-p` mode anything not allowed is denied, and deny rules win over allow rules. Rules limit Claude's tools, not what an allowed command does; for an OS boundary use Claude Code's sandbox setting or a container.
- **Cost:** the launcher runs the main prompt with `--output-format json`, writes the answer text to the log and the run's `total_cost_usd` and token counts to the ledger. The raw JSON is kept as `<log>.json`.
- **Resume:** `claude -p --continue "<follow-up>"` for the latest session in the folder, or `--resume <session-id>`.
- Project rules go in `CLAUDE.md`.
- From inside Claude Code you can also use the Agent tool for subagents. They are good for short, parallel research or review. For long coding runs, prefer separate headless processes in their own worktrees, so their tool output stays out of the supervisor's context.

## Codex (`codex`)
- **Launch:** `codex exec --sandbox workspace-write --model <model> "<prompt>"`. The launcher's profiles map to Codex's OS sandbox: `readonly` = `--sandbox read-only`; `test`, `device` and `edit` = `--sandbox workspace-write` (tests write build output; `report.sh` flags any source edit under `test` or `device`); `full` = `--sandbox danger-full-access`.
- `workspace-write` allows writes only inside the worktree and blocks network by default, so it's the strongest boundary of the presets. A unit that needs the network (package installs) needs a wider sandbox setting: check your version's config.
- **Resume:** `codex exec resume --last "<follow-up>"` (a subcommand, so the launcher places it right after `codex exec`). Override with `AGENT_RESUME_FLAG` if your version differs.
- No context or compact command in exec mode, so `--compact-above` is skipped; no cost in the ledger beyond time and model.
- Project rules go in `AGENTS.md`. Check `codex exec --help` on your version: flags change.

## Other CLIs (Aider, Gemini CLI, ...)
What you need from any CLI:
1. A non-interactive mode that exits when it's done.
2. Auto-approval of tools, scoped to the worktree.
3. A resume or continue flag.
4. Ideally a compact or summarise command, a command that prints context use, and one that prints usage or cost.
5. A way to restrict its tools or commands, for the permission profiles.
`launch-agent.sh` has presets for `kiro`, `claude` and `codex`. For anything else use `AGENT_CLI=custom` and set `AGENT_CMD` (the headless command including its own approval or sandbox flags, prompt is appended), `AGENT_RESUME_FLAG`, `AGENT_CTX_PROMPT`, `AGENT_COMPACT_PROMPT` and `AGENT_USAGE_PROMPT`; leave the prompts empty if the CLI has none, and `--compact-above` is then skipped. `AGENT_PROFILE` is not translated for custom CLIs, but the push guard still applies. Example: `AGENT_CLI=custom AGENT_CMD="codex exec --full-auto" AGENT_MODEL_FLAG=-m ...` (check your CLI's real flags).
If there's no resume, keep a `NOTES.md` in the worktree that the agent updates. Start each follow-up with "read NOTES.md first".

## Model routing
Choose a tier per worker (SKILL.md section 4) and launch with `AGENT_TIER=light|mid|strong`. The launcher resolves the model in this order:
1. `AGENT_MODEL`, if set (not with `--escalate`);
2. `AGENT_MODEL_LIGHT`, `AGENT_MODEL_MID` or `AGENT_MODEL_STRONG`;
3. the first matching line `<cli> <tier> <model>` in `$AGENT_MODELS_FILE` (default `~/.config/agent-supervisor/models.conf`);
4. for Claude Code only, the built-in aliases `haiku`, `sonnet`, `opus`.

Example `models.conf` (use the names your CLI lists: `kiro-cli chat --list-models`, `claude --help`, since they change):
```
# cli    tier    model
kiro     light   <kiro's cheapest coding model>
kiro     mid     <a Sonnet-class model>
kiro     strong  <an Opus-class model>
claude   light   haiku
claude   mid     sonnet
claude   strong  opus
```
The model is passed with `AGENT_MODEL_FLAG` (default `--model`). The tier is remembered in the worktree, so a plain `--resume` keeps it and `--resume --escalate` moves it one step up, passing the new model on resume. Do that only at a unit boundary.
- The supervisor (you) needs judgment more than speed, so it stays on the strongest model. Keep your own context light by not reading agents' full logs: tail them, and read diffs and the checked report instead of transcripts.

## Per-worktree state
The launcher keeps its state in `<git-dir>/agent/` of each worktree (`git rev-parse --absolute-git-dir`), so it's never committed and disappears with the worktree: `tier`, `model`, `profile`, `units`, `owns`, `retries`, `report.txt` (the last extracted report), `check.txt` (the last `report.sh` output) and `ledger.tsv` (one line per run: start, seconds, CLI, profile, tier, model, new or resume, exit code, new commits, report status, cost, tokens, usage text). Reset the retry budget with `rm <git-dir>/agent/retries` only after you've changed something.
