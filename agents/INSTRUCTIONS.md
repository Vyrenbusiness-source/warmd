## warmd

Use `warmd` for every build, test and screenshot. It finds the engine on its own.

- After a code change: `warmd check` (builds, runs only touched tests).
- Unity worktree without an editor of its own: `warmd csc` compiles the changed C# in seconds (the editor's Roslyn, the base's Library).
- Outline before file: `warmd map <file>`.
- Messages to the user: at most 2 lines, result first, no preamble.
- Long runs (Unity tests, a run that waits in the queue) start in the background, then wait for the notification. Never start a second run while one runs. A queued run is no failure: never ESCALATE for it.
- Parallel work: `warmd split <file>`. No polling. Start each `AGENT` line as given; when a `FALLBACK` line follows it (the agent type is not registered in this session), start the `FALLBACK` line instead. `WAIT` tasks share a scene or a slot: split them again later.
- Something cost you time (CI wait, queue, missing tool, unclear doc, flaky test, slow command, long search)? Run `warmd brake "<what>" <minutes lost> "<fix idea>"` at once (machine-wide log, `warmd brakes` ranks them).
- Models per role: `warmd models --list`, change with `warmd models --set role=model`.
- Never leave an agent place empty while startable work exists. A `FREE <n> of <cap> agent places` line (from split, finish, merge, watch, status or a hook) means: run `warmd backlog start` now and start its `AGENT` lines, before anything else. A long step of your own (a bake, a compile, a merge, a CI wait) is no reason to wait: refill first, then integrate. Follow-up work goes into `warmd backlog add "<task line> [| after=<task>]"`; open points of finished agents arrive as `PROPOSED` entries, take them with `warmd backlog accept all`.
- After a split, start `warmd watch` in the background. It exits 3 when an agent was idle for 5 minutes and prints one `WAKE <task>: ...` line per idle agent. Send that line's quoted message to the named agent, then start `warmd watch` again. An `OVER` line (time budget passed) comes with an `AGENT` line: stop the old agent, start the new one. Exit 3 with a `FREE` line: start the backlog as above. Exit 4 (an `ESCALATE` or `SHIP` line, then `OPEN batch still runs`) needs you, the batch goes on: act on it, then start `warmd watch` again. Exit 0 means the batch is over.
