#!/usr/bin/env bash
# warmd split and its worktrees: a git worktree add that fails after it made the worktree, one task that gets no
# worktree while the next lines still split, a task branch that lives in a folder named after an older task.
# No engine needed.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WARMD="$HERE/bin/warmd"
TMP="$(mktemp -d)"
export XDG_CACHE_HOME="$TMP/cache" WARMD_NO_PREWARM=1 WARMD_TRANSCRIPTS="$TMP/transcripts"
unset CLAUDE_PROJECT_DIR CLAUDE_CODE_SESSION_ID
fails=0
expect() { if echo "$3" | grep -qE "$2"; then echo "ok   $1"; else echo "FAIL $1: wanted /$2/, got: $(echo "$3" | head -5)"; fails=$((fails+1)); fi; }
refuse() { if echo "$3" | grep -qE "$2"; then echo "FAIL $1: unwanted /$2/ in: $(echo "$3" | grep -E "$2" | head -3)"; fails=$((fails+1)); else echo "ok   $1"; fi; }
mkdir -p "$TMP/app"; cd "$TMP/app" || exit 1
git init -q -b main .; git config user.name t; git config user.email t@example.com; git config core.autocrlf false
echo '{ "name": "t" }' > package.json; printf '.warmd\n' > .gitignore
mkdir -p src; for f in a b c d e; do echo "$f" > "src/$f.ts"; done
git add -A; git commit -qm init
wtd="$(dirname "$PWD")/.warmd-worktrees/app"

# (1) git makes the worktree and still exits 1 (a post-checkout hook that fails): split takes the worktree, no second add
printf '#!/bin/sh\nexit 1\n' > .git/hooks/post-checkout; chmod +x .git/hooks/post-checkout
printf 'h1 | goal | y | src/a.ts\nh2 | goal | y | src/b.ts\n' > t1.txt
out="$("$WARMD" split t1.txt 2>&1)"; rc=$?
refuse "no second add after a failed one" 'already used by worktree|already exists' "$out"
expect "the first task gets its worktree" '^AGENT h1: ' "$out"
expect "the second task is split too" '^AGENT h2: ' "$out"
expect "the summary names both" "^OK h1.*
OK h2" "$(echo "$out" | grep -E '^(OK|FAIL) h[12]')"
expect "split ends with exit 0" '^0$' "$rc"
rm -f .git/hooks/post-checkout
"$WARMD" batch-done >/dev/null

# (2) the first task gets no worktree (its folder is a file): FAIL for it, the next line still splits, exit 1
echo blocker > "$wtd/f1"
printf 'f1 | goal | y | src/c.ts\nf2 | goal | y | src/d.ts\n' > t2.txt
out="$("$WARMD" split t2.txt 2>&1)"; rc=$?
expect "the failed task says why" '^FAIL f1: worktree not created: fatal: ' "$out"
expect "the line after a failed one is split" '^AGENT f2: ' "$out"
expect "the summary lists FAIL and OK per task" "^FAIL f1: .*
OK f2" "$(echo "$out" | sed -n '/^AGENT f2/,$p' | grep -E '^(OK|FAIL) f[12]')"
expect "the last line counts the failed task" '^OK 1 tasks split, 1 failed: f1\.' "$out"
expect "split with a failed task ends with exit 1" '^1$' "$rc"
refuse "the failed task owns no files in the brief" '^- f1:' "$(cat "$(git rev-parse --path-format=absolute --git-common-dir)/warmd-shared.md")"
rm -f "$wtd/f1"
"$WARMD" batch-done >/dev/null

# (3) the task's branch lives in a folder named after an older task, and the folder of its own name holds another
# running task: split takes the worktree of the branch, it adds no new one ("already used by worktree" before)
git worktree add -q -b warmd/r1 "$wtd/older-name" HEAD
git worktree add -q -b warmd/other "$wtd/r1" HEAD; mkdir -p .warmd/tasks; echo "Task other" > .warmd/tasks/other.md
printf 'r1 | goal | y | src/e.ts\n' > t3.txt
out="$("$WARMD" split t3.txt 2>&1)"
refuse "a branch in another folder is no add error" 'already used by worktree|FAIL' "$out"
expect "its task file names the folder it lives in" 'older-name' "$(head -1 .warmd/tasks/r1.md)"
expect "no second worktree for the branch" '^1$' "$(git worktree list | grep -c '\[warmd/r1\]')"
expect "the OK line of the task names its worktree" '^OK r1: .*/older-name$' "$out"
expect "where-task finds the worktree under an older name" '/older-name$' "$("$WARMD" where-task r1)"
expect "where-task without a name lists every task" "^r1	.*/older-name$" "$("$WARMD" where-task)"
out="$("$WARMD" where-task nosuch 2>&1)"; rc=$?
expect "where-task of an unknown task fails" '^FAIL no worktree holds warmd/nosuch' "$out"
expect "where-task of an unknown task ends with exit 1" '^1$' "$rc"
"$WARMD" batch-done >/dev/null

# (4) reuse: an old worktree of an unfinished task and one with commits of its own stay, the merged one with its cache
# (node_modules) is taken; checked without a git status per worktree, the old loop cost nine programs for each
git worktree add -q -b warmd/o-own "$wtd/o-own" HEAD; mkdir -p "$wtd/o-own/node_modules"; echo "Task o-own" > .warmd/tasks/o-own.md
git worktree add -q -b warmd/o-ahead "$wtd/o-ahead" HEAD; mkdir -p "$wtd/o-ahead/node_modules"
( cd "$wtd/o-ahead" && echo x > ahead.txt && git add ahead.txt && git commit -qm ahead )
git worktree add -q -b warmd/o-free "$wtd/o-free" HEAD; mkdir -p "$wtd/o-free/node_modules"
printf 'q1 | goal | y | src/a.ts\n' > t4.txt
out="$("$WARMD" split t4.txt 2>&1)"
expect "the merged worktree with its cache is reused" 'o-free' "$(head -1 .warmd/tasks/q1.md)"
expect "the unfinished task keeps its worktree" '\[warmd/o-own\]' "$(git worktree list | grep o-own)"
expect "the worktree with its own commits keeps them" '\[warmd/o-ahead\]' "$(git worktree list | grep o-ahead)"

# (5) a step over WARMD_SPLIT_SAY seconds says what split waits for (a slow checkout looked like a hang)
printf '#!/bin/sh\nsleep 5\n' > .git/hooks/post-checkout; chmod +x .git/hooks/post-checkout
printf 'q2 | goal | y | src/b.ts\n' > t5.txt
out="$(WARMD_SPLIT_SAY=2 "$WARMD" split t5.txt 2>&1)"
expect "a slow worktree add prints one WAIT line" '^WAIT split q2: its worktree \(git worktree add, or a free one reused\) \([0-9]+s\)$' "$out"
expect "one line for the step, not one per poll" '^1$' "$(echo "$out" | grep -c '^WAIT split q2: its worktree')"
rm -f .git/hooks/post-checkout

rm -rf "$TMP"
[ $fails = 0 ] && echo "splitwt: all ok" || echo "splitwt: $fails failed"
[ $fails = 0 ]
