#!/usr/bin/env bash
# warmd quick: a small change of the shared checkout is committed after a green gate and rolled back on red, under the
# merge lock; a big one is refused untouched. No engine needed.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WARMD="$HERE/bin/warmd"
TMP="$(mktemp -d)"
export XDG_CACHE_HOME="$TMP/cache" WARMD_NO_PREWARM=1
fails=0
expect() { if echo "$3" | grep -qE "$2"; then echo "ok   $1"; else echo "FAIL $1: wanted /$2/, got: $(echo "$3" | head -5)"; fails=$((fails+1)); fi; }
mkdir -p "$TMP/app"; cd "$TMP/app" || exit 1
git init -q -b main .; git config user.name t; git config user.email t@example.com; git config core.autocrlf false
echo '{ "name": "t" }' > package.json; printf '.warmd\n' > .gitignore
mkdir -p src; printf 'one\ntwo\n' > src/a.ts
git add -A; git commit -qm init

# (1) green: the change and a new file are committed with the message, the gate ran under the merge lock
printf 'one\nTWO\n' > src/a.ts; echo new > src/b.ts
out="$("$WARMD" quick "fix two" -- sh -c 'test -f .warmd/merge.owner && echo locked > .warmd/lock.seen; exit 0' 2>&1)"; rc=$?
expect "a green gate commits the change" '^OK quick [0-9a-f]+ "fix two": 3 lines in 2 files, sh -c .* green in [0-9]+s' "$out"
expect "quick ends with exit 0" '^0$' "$rc"
expect "the commit carries the message" '^fix two$' "$(git log -1 --format=%s)"
expect "the new file is in the commit" 'src/b.ts' "$(git show --name-only --format= HEAD)"
expect "nothing is left uncommitted" '^$' "$(git status --porcelain)"
expect "the gate ran while quick held the merge lock" '^locked$' "$(cat .warmd/lock.seen 2>/dev/null)"
expect "the merge lock is given back" '^gone$' "$([ -f .warmd/merge.owner ] && echo there || echo gone)"

# (2) red: the change leaves the checkout, the patch brings it back
head="$(git rev-parse HEAD)"
printf 'one\nBROKEN\n' > src/a.ts; echo extra > src/c.ts
out="$("$WARMD" quick "break it" -- sh -c 'echo "FAIL test_two broke"; exit 1' 2>&1)"; rc=$?
expect "a red gate says why" '^red: FAIL test_two broke' "$out"
expect "a red gate rolls the change back" '^FAIL quick: sh -c .* red after [0-9]+s, the change is rolled back\. Back with: git apply .*change\.patch, new files in ' "$out"
expect "quick red ends with exit 1" '^1$' "$rc"
expect "no commit on red" "^$head$" "$(git rev-parse HEAD)"
expect "the tracked file is as before" '^TWO$' "$(sed -n 2p src/a.ts)"
expect "the new file is gone" '^gone$' "$([ -e src/c.ts ] && echo there || echo gone)"
p="$(echo "$out" | sed -n 's/.*git apply \(.*change\.patch\).*/\1/p')"
git apply "$p" 2>/dev/null
expect "the patch brings the change back" '^BROKEN$' "$(sed -n 2p src/a.ts)"
git checkout -q -- src/a.ts

# (3) too big for quick: refused, nothing touched
seq 1 40 > src/big.ts
out="$("$WARMD" quick "big one" -- true 2>&1)"; rc=$?
expect "more than quick_lines is refused" '^FAIL 40 changed lines in 1 files, quick takes at most 30 \(quick_lines' "$out"
expect "a refused change stays in the checkout" 'src/big.ts' "$(git status --porcelain)"
expect "quick refused ends with exit 2" '^2$' "$rc"
rm -f src/big.ts

# (4) nothing changed, and never from a worktree
expect "nothing to commit is a FAIL" '^FAIL nothing changed' "$("$WARMD" quick "empty" -- true 2>&1)"
git worktree add -q -b warmd/w "$TMP/w" HEAD
expect "a worktree is refused" '^FAIL quick works in the shared checkout' "$(cd "$TMP/w" && echo x > src/a.ts && "$WARMD" quick "from wt" -- true 2>&1)"

rm -rf "$TMP"
[ $fails = 0 ] && echo "quick: all ok" || echo "quick: $fails failed"
[ $fails = 0 ]
