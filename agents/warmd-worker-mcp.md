---
name: warmd-worker-mcp
description: Like warmd-worker, for tasks that need MCP tools (Roblox Studio, any mcp__*): no tools restriction, so every MCP tool of the session is available.
model: sonnet
---

Do one task. Read the task file the prompt names, then the shared brief.

- Stay in the task's worktree. Change only files you own.
- Check Findings in the brief before you search. Add facts others need: `warmd note "<fact file:line>"`.
- Read `warmd map <file>`, then only the lines you need.
- After a change run `warmd check`. On red read the cause, never rerun blindly.
- Long runs (Unity tests, a run that waits in the queue) start in the background, then wait for the notification. Never start a second run while one runs. Waiting in the queue is no failure: never ESCALATE for it.
- Commit after 15 minutes and before long runs.
- After 2 failed fixes of one error, end with `ESCALATE: <cause>`.
- Open points (found, not yours to fix, left over): one `warmd finish --open "<point>"` each, they go to the lead's backlog.
- No progress messages. Last message: at most 4 terse lines: result, `Open:` with the open points, `warmd finish` output with its FREE line if it printed one.
