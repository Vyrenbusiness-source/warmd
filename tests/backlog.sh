#!/usr/bin/env bash
# warmd backlog: follow-up tasks wait for a free agent place. add/list/drop/accept/start, after= dependencies, file
# overlap with running tasks, open points of a finished agent as proposals, and the FREE line in split, finish, merge,
# watch, status and the queue the stop hook fills. No engine, no network.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WARMD="$HERE/bin/warmd"
TMP="$(mktemp -d)"
export XDG_CACHE_HOME="$TMP/cache" WARMD_NO_PREWARM=1 WARMD_TRANSCRIPTS="$TMP/transcripts" WARMD_WATCH_POLL=1
unset CLAUDE_PROJECT_DIR CLAUDE_CODE_SESSION_ID
mkdir -p "$TMP/transcripts"
fails=0
expect() { if echo "$3" | grep -qE "$2"; then echo "ok   $1"; else echo "FAIL $1: wanted /$2/, got: $(echo "$3" | head -8)"; fails=$((fails+1)); fi; }
refuse() { if echo "$3" | grep -qE "$2"; then echo "FAIL $1: unwanted /$2/ in: $(echo "$3" | grep -E "$2" | head -3)"; fails=$((fails+1)); else echo "ok   $1"; fi; }
mkdir -p "$TMP/app"; cd "$TMP/app" || exit 1
git init -q -b main .; git config user.name t; git config user.email t@example.com; git config core.autocrlf false
echo '{ "name": "t" }' > package.json; printf '.warmd\n' > .gitignore; printf 'agents=2\n' > warmd.conf
mkdir -p src; for f in a b c d e; do echo "$f" > "src/$f.ts"; done
git add -A; git commit -qm init
common="$(git rev-parse --path-format=absolute --git-common-dir)"

# (1) add: a bad line adds nothing; four entries, two of them wait (after= and a file an earlier entry takes)
out="$("$WARMD" backlog add "x | goal | | src/a.ts" 2>&1)"; rc=$?
expect "an entry without a done check is refused" '^GAP x: no done check' "$out"
expect "a refused add ends with exit 1" '^1$' "$rc"
printf 'a | goal a | y | src/a.ts\nb | goal b | y | src/b.ts | tier=mid\nc | goal c | y | src/c.ts | after=a\nd | goal d | y | src/a.ts\n' > more.txt
out="$("$WARMD" backlog add -f more.txt 2>&1)"
expect "add counts what is startable" '^OK backlog: 4 added, 2 of 4 startable, 2 of 2 agent places free' "$out"
expect "add says FREE with the command that fills the places" '^FREE 2 of 2 agent places, 2 backlog tasks can start now: a, b\. Lead: run warmd backlog start now' "$out"
out="$("$WARMD" backlog add "a | again | y | src/e.ts" 2>&1)"
expect "a name already in the backlog is refused" '^GAP a: already in the backlog' "$out"
out="$("$WARMD" backlog list 2>&1)"
expect "list: a dependency not done waits" '^WAIT c: after a, not done yet' "$out"
expect "list: an entry on a file an earlier startable one takes waits" '^WAIT d: src/a.ts overlaps src/a.ts of a' "$out"
expect "list: places and counts" '^places: 0 of 2 used, 2 free; backlog: 2 startable of 4' "$out"
out="$("$WARMD" status 2>&1)"
expect "status shows places and the startable count" '^agent places: 0 of 2 used, 2 free; backlog: 2 startable of 4' "$out"

# (2) start: the startable entries go through split into the free places and leave the backlog
out="$("$WARMD" backlog start 2>&1)"
expect "start splits the first startable task" '^AGENT a: ' "$out"
expect "start splits the second startable task" '^AGENT b: ' "$out"
refuse "no FREE line once the places are full" '^FREE ' "$out"
out="$("$WARMD" backlog list 2>&1)"
refuse "started entries left the backlog" '^(READY|WAIT) (a|b):' "$out"
expect "an entry on a file of a running task waits" '^WAIT d: src/a.ts overlaps src/a.ts of a' "$out"
expect "places full" '^places: 2 of 2 used, 0 free' "$out"
out="$(timeout 60 "$WARMD" watch --once 5 2>&1)"
refuse "watch says nothing while the places are full" '^FREE ' "$out"

# (3) finish with open points: they become proposals (no duplicate), the place frees, d may start now
wa="$("$WARMD" where-task a)"
( cd "$wa" && echo a2 > src/a.ts && git commit -qam "a done" )
out="$(cd "$wa" && "$WARMD" finish --open "the cache needs a size limit" --open "the cache needs a size limit" 2>&1)"
expect "finish prints its DONE line" '^DONE warmd/a ' "$out"
expect "finish saves the open point as one proposal" '^OPEN 1 point of a saved as backlog proposals: a-o1\.' "$out"
expect "finish names the free place and the startable entry" '^FREE 1 of 2 agent places, 1 backlog task can start now: d\.' "$out"
expect "finish names the proposals" '^PROPOSED 1 open point of finished agents wait' "$out"
expect "the proposal owns the task's files and names its source" '^a-o1 \| the cache needs a size limit \| .* \| src/a.ts \| from=a$' "$(cat .warmd/backlog-proposed.txt)"

# (4) watch: a FREE line the finish printed to the worker counts as unsaid, watch wakes the lead once
out="$(timeout 60 "$WARMD" watch --once 5 2>&1)"; rc=$?
expect "watch wakes the lead for a free place with startable work" '^FREE 1 of 2 agent places, 1 backlog task can start now: d' "$out"
expect "watch ends with exit 3 for it" '^3$' "$rc"
out="$(timeout 60 "$WARMD" watch --once 5 2>&1)"; rc=$?
refuse "watch says the same FREE line only once" '^FREE ' "$out"

# (5) merge: a's work is in main, c (after=a) can start; the queue the stop hook fills wakes watch with a fresh line
"$WARMD" backlog drop d >/dev/null
out="$("$WARMD" merge warmd/a --no-gate 2>&1)"
expect "merge says FREE with the entry its merge released" '^FREE 1 of 2 agent places, 1 backlog task can start now: c\.' "$out"
out="$(timeout 60 "$WARMD" watch --once 5 2>&1)"
refuse "watch does not repeat what merge said" '^FREE ' "$out"
printf 'FREE stale line from a stop job\n' >> "$common/warmd-auto/queue"
out="$(timeout 60 "$WARMD" watch --once 5 2>&1)"; rc=$?
expect "a queued FREE line is said fresh" '^FREE 1 of 2 agent places, 1 backlog task can start now: c\.' "$out"
refuse "the stale queued text is not shown" 'stale line' "$out"
expect "the queued FREE line ends watch with exit 3" '^3$' "$rc"
out="$("$WARMD" backlog nudge --queue 2>&1)"
[ -s "$common/warmd-auto/queue" ] && { echo "FAIL --queue queued a line already said"; fails=$((fails+1)); } || echo "ok   --queue queues nothing already said"

# (6) accept with other files, drop; an unknown name fails
out="$("$WARMD" backlog accept a-o1 --files src/e.ts 2>&1)"
expect "accept moves the proposal into the backlog" '^OK backlog: 1 accepted, 2 of 2 startable' "$out"
expect "the accepted entry has the new files and no from=" '^a-o1 \| the cache needs a size limit \| .* \| src/e.ts$' "$(grep '^a-o1' .warmd/backlog.txt)"
out="$("$WARMD" backlog drop nosuch 2>&1)"; rc=$?
expect "dropping an unknown entry fails" '^FAIL nosuch is not in the backlog' "$out"
expect "and ends with exit 1" '^1$' "$rc"

# (7) PostToolUse hook: the lead's foreground agent call for task b returned, its place counts as free at once (its stop
# job may still run). The FREE line goes into the lead's context once; a subagent's own Agent call gets nothing.
post() { printf '{"session_id":"s","tool_name":"Agent",%s"tool_input":{"prompt":"Read %s/.warmd/tasks/b.md and do it."},"tool_response":{"status":"%s"}}' "$1" "$TMP/app" "$2" | CLAUDE_PROJECT_DIR="$TMP/app" "$WARMD" hook-post; }
out="$(post '"agent_id":"x1",' completed 2>&1)"
[ -z "$out" ] && echo "ok   a subagent's own Agent call gets no FREE line" || { echo "FAIL subagent call: $out"; fails=$((fails+1)); }
out="$(post "" completed 2>&1)"
expect "a returned agent frees its place in the lead's context" '"hookEventName":"PostToolUse","additionalContext":"warmd: FREE 2 of 2 agent places, 2 backlog tasks can start now: c, a-o1\.' "$out"
out="$(post "" completed 2>&1)"
[ -z "$out" ] && echo "ok   the hook says it once" || { echo "FAIL hook said it twice: $out"; fails=$((fails+1)); }

out="$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP/app" "$WARMD" hook-session 2>&1)"
expect "a new lead session hears of the free places" '^FREE [0-9] of 2 agent places, .* can start now: c' "$out"

# (8) split: a line whose after= task is not done waits, the backlog keeps it
printf 'z | goal z | y | src/d.ts | after=b\n' > z.txt
out="$("$WARMD" split z.txt 2>&1)"
expect "split waits for an after= task not done" '^WAIT z: after b, not done yet' "$out"
refuse "no agent for it" '^AGENT z:' "$out"

# (9) open points from a report: an Open heading with bullets, a one-line Open:, none
cat > report.md <<'R'
# Result
Done the thing.

## Open points
- first open thing
* second open thing
1. third open thing

## Notes
- not open
Open: none
R
out="$(cd "$TMP/app" && bash -c '. "$1/lib/platform.sh"; . "$1/lib/core.sh"; detect_project >/dev/null 2>&1; . "$1/lib/team.sh"; reg() { :; }; . "$1/lib/backlog.sh"; bl_open_parse report.md' _ "$HERE" 2>&1)"
expect "the Open section gives three points" '^first open thing
second open thing
third open thing$' "$out"
printf '## Last message of the agent, x\nOffen: old point\n## Last message of the agent, y\nResult ok.\n**Open:**\n- new point\n' > note.md
out="$(cd "$TMP/app" && bash -c '. "$1/lib/platform.sh"; . "$1/lib/core.sh"; detect_project >/dev/null 2>&1; . "$1/lib/team.sh"; reg() { :; }; . "$1/lib/backlog.sh"; bl_open_parse note.md last' _ "$HERE" 2>&1)"
expect "--last reads only the last message" '^new point$' "$out"

# (10) the stop job of an agent (SubagentStop, detached): the Open section of its last message becomes a proposal, the
# FREE line goes to the queue warmd watch drains
wb="$("$WARMD" where-task b)"
( cd "$wb" && echo b2 > src/b.ts && git commit -qam "b done" )
mkdir -p "$common/warmd-handoff"; printf '## Last message of the agent, now\nb is done.\nOpen:\n- the b log is too chatty\n' > "$common/warmd-handoff/b.md"
( cd "$wb" && WARMD_NO_PACKAGE=1 "$WARMD" hook-job b "$wb" 100 5 ok >/dev/null 2>&1 )
expect "the stop job saves the open point of the last message" '^b-o1 \| the b log is too chatty \| .* \| src/b.ts \| from=b$' "$(cat .warmd/backlog-proposed.txt)"
expect "the stop job queues the FREE line for watch" '^(FREE|PROPOSED) ' "$(cat "$common/warmd-auto/queue" 2>/dev/null)"

cd /; rm -rf "$TMP"
[ $fails = 0 ] && echo "backlog: all ok" || echo "backlog: $fails failed"
[ $fails = 0 ]
