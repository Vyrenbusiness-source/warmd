#!/usr/bin/env bash
# Handoffs that save the next agent its reading, and worker branches that stay where the lead wants them: tool calls
# alone never force a handoff while the context is small; handoff_pct and handoff_calls come from warmd.conf; the note
# lists the changed files, the files the agent read (from its transcript), the last red run with its error lines and the
# next command; the agent's own handoff after the automatic one is the same round; push=off keeps worker branches local
# and finish says where the branch went. Driven by hook JSON as Claude Code sends it. No network.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WARMD="$HERE/bin/warmd"
TMP="$(mktemp -d)"
command -v cygpath >/dev/null 2>&1 && TMP="$(cygpath -u "$(cygpath -l -m "$TMP")")"
export XDG_CACHE_HOME="$TMP/cache" AUTO_EVERY=0 WARMD_TRANSCRIPTS="$TMP/transcripts" WARMD_NO_RAM_WAIT=1 WARMD_PHASE_SAY=0
unset AUTO_PCT AUTO_CALLS
fails=0
expect() { if echo "$3" | grep -qE "$2"; then echo "ok   $1"; else echo "FAIL $1: wanted /$2/, got: $(echo "$3" | head -4)"; fails=$((fails+1)); fi; }
refute() { if echo "$3" | grep -qE "$2"; then echo "FAIL $1: unwanted /$2/ in: $(echo "$3" | grep -E "$2" | head -2)"; fails=$((fails+1)); else echo "ok   $1"; fi; }
. "$HERE/lib/platform.sh"

B="$TMP/origin.git"; git init -q --bare "$B"
R="$TMP/repo"; mkdir -p "$R" && cd "$R" && git init -q -b main . && git config core.autocrlf false && git config user.name t && git config user.email t@example.com || exit 1
printf 'test=echo "error: expected 1, got 2"; exit 1\n' > warmd.conf; printf '.warmd\n' > .gitignore
git add -A && git commit -qm init && git remote add origin "$B" && git push -q -u origin main || exit 1
WT="$TMP/wt"; git worktree add -q -b warmd/t "$WT" main
C="$(git rev-parse --path-format=absolute --git-common-dir)"
TF="$R/.warmd/tasks/t.md"; mkdir -p "${TF%/*}" "$C/warmd-handoff"
task() { printf 'Task t. First run: cd "%s".\nGoal: fix a\nDone when: a fixed\nBudget: under %sk tokens.\n' "$(native_path "$WT")" "$1" > "$TF"; }
task 100; printf '%s\nmid\n' "$(native_path "$TF")" > "$C/warmd-handoff/t.task"
( cd "$WT" && mkdir -p src && echo a > src/a.txt && git add src && git commit -qm "a" && "$WARMD" test >/dev/null 2>&1 )

# A subagent transcript: the task in the first message, a Read of src/a.txt, <calls> tool calls, 2227 tokens in the last turn
TD="$TMP/transcripts/p/s1/subagents"; mkdir -p "$TD"
transcript() { # file calls
  local i u='"usage":{"input_tokens":20,"cache_creation_input_tokens":200,"cache_read_input_tokens":2000,"output_tokens":7}'
  {
    printf '{"type":"user","message":{"role":"user","content":"Read %s and do it."}}\n' "$(native_path "$TF")"
    printf '{"type":"assistant","message":{"id":"m0","content":[{"type":"tool_use","id":"r0","name":"Read","input":{"file_path":"%s/src/a.txt"}}],%s}}\n' "$(native_path "$WT")" "$u"
    for (( i = 1; i < $2; i++ )); do printf '{"type":"assistant","message":{"id":"m%s","content":[{"type":"tool_use","id":"t%s","name":"Bash","input":{}}],%s}}\n' "$i" "$i" "$u"; done
  } > "$1"
}
pre() { printf '{"session_id":"s1","transcript_path":"%s","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"}}' "$(native_path "$1")" | "$WARMD" hook-pre; }

# ---- tool calls alone: no handoff while the context is small ----
transcript "$TD/agent-a.jsonl" 61
out="$(pre "$TD/agent-a.jsonl")"
[ -z "$out" ] && [ ! -f "$C/warmd-handoff/t.md" ] && echo "ok   61 tool calls at 2% of the budget: no handoff" || { echo "FAIL handoff at 2%: $out"; fails=$((fails+1)); }

# ---- handoff_calls=0 in warmd.conf: no call limit, also at 44% ----
task 5; printf 'handoff_calls=0\n' >> "$R/warmd.conf"
transcript "$TD/agent-b.jsonl" 61
out="$(pre "$TD/agent-b.jsonl")"
[ -z "$out" ] && [ ! -f "$C/warmd-handoff/t.md" ] && echo "ok   handoff_calls=0: no call limit" || { echo "FAIL handoff with handoff_calls=0: $out"; fails=$((fails+1)); }
git -C "$R" checkout -q -- warmd.conf

# ---- 61 calls at 44%: the hook hands off, the note carries what the next agent needs ----
transcript "$TD/agent-c.jsonl" 61
out="$(pre "$TD/agent-c.jsonl")"
expect "61 tool calls at 44% of the budget: handoff and deny" '"deny".*61 tool calls, 44% of the budget' "$out"
note="$(cat "$C/warmd-handoff/t.md" 2>&1)"
expect "the note names the changed files" '^Changed files: src/a\.txt$' "$note"
expect "the note lists the files the agent read, from its transcript" '^Files already read \(open one again only to change it\): src/a\.txt$' "$note"
expect "the note names the last red run" '^Last run red: warmd test all \(exit 1 at ' "$note"
expect "with its error line" '^    error: expected 1, got 2$' "$note"

# ---- the agent's own handoff after the automatic one: the same round, with its findings and next command ----
out="$(cd "$WT" && "$WARMD" handoff t "found the constant in src/a.txt:1" "change it" --cmd "warmd test" --read "src/a.txt:1 holds a, wanted b" 2>&1)"
expect "handoff prints the AGENT line that points at the note" '^AGENT t: .*it lists the files already read, the last red run and the next command; continue from there' "$out"
note="$(cat "$C/warmd-handoff/t.md" 2>&1)"
[ "$(grep -c '^## Handoff' <<< "$note")" = 1 ] && echo "ok   the agent's handoff replaces the automatic one: one round" || { echo "FAIL rounds: $(grep '^## Handoff' <<< "$note")"; fails=$((fails+1)); }
refute "the automatic text is gone" '^Done: Automatic handoff' "$note"
expect "the next command is in the note" '^Next command: warmd test$' "$note"
expect "the findings are in the note" '^Findings: src/a\.txt:1 holds a, wanted b$' "$note"
expect "the files read are found from the transcript without the hook" '^Files already read .*: src/a\.txt$' "$note"
for i in 2 3; do (cd "$WT" && git commit -q --allow-empty -m "r$i" && "$WARMD" handoff t "round $i" "more" >/dev/null 2>&1); done
out="$(cd "$WT" && git commit -q --allow-empty -m r4 && "$WARMD" handoff t "round 4" "more" 2>&1)"
expect "three rounds at most" '^FAIL t was handed off 3 times' "$out"

# ---- finish says where the branch went; push=off keeps it local ----
out="$(cd "$WT" && "$WARMD" finish 2>&1)"
expect "finish names the remote branch it pushed" '^DONE warmd/t .*, pushed to origin/warmd/t' "$out"
( cd "$WT" && printf 'push=off\n' >> warmd.conf && git commit -qam "push off" )
out="$(cd "$WT" && "$WARMD" finish 2>&1)"
expect "push=off: finish keeps the branch local and says so" '^DONE warmd/t .*, kept local \(push=off in warmd\.conf\)' "$out"
[ "$(git --git-dir="$B" rev-parse refs/heads/warmd/t)" != "$(git -C "$WT" rev-parse HEAD)" ] && echo "ok   and nothing was pushed" || { echo "FAIL push=off pushed"; fails=$((fails+1)); }
out="$(cd "$WT" && git commit -q --allow-empty -m r5 && rm -f "$C/warmd-handoff/t.md" && "$WARMD" handoff t "x" "y" 2>&1)"
[ "$(git --git-dir="$B" rev-parse refs/heads/warmd/t)" != "$(git -C "$WT" rev-parse HEAD)" ] && echo "ok   push=off: handoff pushes nothing either" || { echo "FAIL handoff pushed with push=off"; fails=$((fails+1)); }

cd "$HERE" || exit 1
rm -rf "$TMP" 2>/dev/null
echo; [ $fails = 0 ] && echo "handoff: all green" || echo "handoff: $fails failed"
exit $fails
