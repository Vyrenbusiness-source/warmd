#!/usr/bin/env bash
# The project's own runner and the merge gate, with a stub engine for Godot: test= as a template ({test}, {godot}) runs
# one named test per engine start, cached and queued; test_fail and test_ok judge its output; test_alone tests take every
# heavy slot and a red one runs once more alone in the gate; warmd merge takes its tests from --gate-tests, gate_tests=
# and the Done when line of the task, and imports first when the merge changed a sound or an image.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WARMD="$HERE/bin/warmd"
TMP="$(mktemp -d)"
command -v cygpath >/dev/null 2>&1 && TMP="$(cygpath -u "$(cygpath -l -m "$TMP")")"
export XDG_CACHE_HOME="$TMP/cache" WARMD_NO_PREWARM=1 WARMD_TRANSCRIPTS="$TMP/transcripts" WARMD_NO_RAM_WAIT=1 WARMD_NO_DISK_CHECK=1 WARMD_PHASE_SAY=0
fails=0
expect() { if echo "$3" | grep -qE "$2"; then echo "ok   $1"; else echo "FAIL $1: wanted /$2/, got: $(echo "$3" | head -4)"; fails=$((fails+1)); fi; }
refute() { if echo "$3" | grep -qE "$2"; then echo "FAIL $1: unwanted /$2/ in: $(echo "$3" | grep -E "$2" | head -2)"; fails=$((fails+1)); else echo "ok   $1"; fi; }

# Stub engine. --import: class cache from the scripts, counted. -s tests/_run_only.gd: runs tests/$ONLY like the game's
# runner: a test file with "red" fails (exit 1), "scripterror" prints a SCRIPT ERROR and exits 0, "flaky" fails while
# $S/flaky exists (and removes it), "slots" writes how many heavy slots are held while it runs. Every run is logged.
S="$TMP/engine"; mkdir -p "$S"
cat > "$S/godot" <<'STUB'
#!/usr/bin/env bash
S="$(dirname "$0")"; P=""; imp=0; run=""
while [ $# -gt 0 ]; do case "$1" in --version) echo 4.7.stable; exit 0;; --path) P="$2"; shift;; --import) imp=1;; -s) run="$2"; shift;; esac; shift; done
if [ $imp = 1 ]; then
  echo x >> "$S/imports"; mkdir -p "$P/.godot"
  { echo 'list=[{'; (cd "$P" && grep -r -m1 -H --include='*.gd' --exclude-dir='.?*' '^class_name ' .) | while IFS= read -r l; do r="${l#./}"; printf '"class": &"%s",\n"path": "res://%s"\n' "${l##*class_name }" "${r%%:*}"; done; echo '}]'; } > "$P/.godot/global_script_class_cache.cfg"
  exit 0
fi
[ "$run" = tests/_run_only.gd ] || exit 0
echo "$ONLY" >> "$S/runs"
f="tests/$ONLY"; [ -f "$f" ] || { echo "no such test $ONLY"; exit 1; }
grep -q slots "$f" && { ls "$XDG_CACHE_HOME/warmd/slots" | grep -c '^[0-9]' > "$S/held"; }
grep -q red "$f" && { echo "FAIL  ${ONLY%.gd}::test_one  expected 1"; echo "RESULT unit: 0 bestanden, 1 fehlgeschlagen"; exit 1; }
grep -q scripterror "$f" && { echo "SCRIPT ERROR: Invalid call in res://x.gd:3"; echo "RESULT unit: 1 bestanden, 0 fehlgeschlagen"; exit 0; }
grep -q flaky "$f" && [ -f "$S/flaky" ] && { rm -f "$S/flaky"; echo "FAIL  ${ONLY%.gd}::test_frame  0.78 ms over 0.5 ms"; exit 1; }
grep -q nosummary "$f" && exit 0
echo "PASS  ${ONLY%.gd}"; echo "RESULT unit: 1 bestanden, 0 fehlgeschlagen"
STUB
chmod +x "$S/godot"
export WARMD_GODOT="$S/godot"
count() { [ -f "$1" ] && grep -c . "$1" || echo 0; }

G="$TMP/game"; mkdir -p "$G/tests" "$G/art"; cd "$G" || exit 1
git init -q -b main .; git config user.name t; git config user.email t@example.com; git config core.autocrlf false
printf '[application]\nconfig/name="g"\n' > project.godot
printf '.warmd\n.godot/\n' > .gitignore
printf 'extends SceneTree\n' > tests/_run_only.gd
for t in test_a test_c; do printf 'extends Node\n# green\n' > "tests/$t.gd"; done
printf 'extends Node\n# red\n' > tests/test_red.gd
printf 'extends Node\n# scripterror\n' > tests/test_err.gd
printf 'extends Node\n# nosummary\n' > tests/test_cut.gd
printf 'extends Node\n# flaky slots\n' > tests/test_ui_perf.gd
echo old-sound > art/shot.ogg
cat > warmd.conf <<'EOF'
test=ONLY={test}.gd {godot} --headless --path . --fixed-fps 60 -s tests/_run_only.gd
test_fail=^FAIL|SCRIPT ERROR|WATCHDOG
test_ok=^RESULT
test_alone=_perf$
slots=2
EOF
git add -A; git commit -qm init
"$S/godot" --path "$PWD" --import; rm -f "$S/imports"

# ---- problem 1: the template runs the named test, its name inside an env assignment ----
out="$(WARMD_BASE=1 "$WARMD" test test_a 2>&1)"
expect "warmd test <name> runs the test= template" '^OK .*test test_a' "$out"
expect "the name lands in the template where {test} stands" '^test_a\.gd$' "$(cat "$S/runs")"
out="$(WARMD_BASE=1 "$WARMD" test test_a 2>&1)"
expect "the same test on the same code answers from the cache" '^OK cached, code unchanged' "$out"
[ "$(count "$S/runs")" = 1 ] && echo "ok   a cache hit starts no engine" || { echo "FAIL cache hit ran the engine: $(cat "$S/runs")"; fails=$((fails+1)); }
out="$(WARMD_BASE=1 "$WARMD" test 'test_a,test_c' 2>&1)"
expect "a list runs each test once, the cached one from the cache" 'OK cached.*' "$out"
expect "and the new one for real" '^OK .*test test_c' "$out"
out="$(WARMD_BASE=1 "$WARMD" test 2>&1)"
expect "no name and no test_all=: said, nothing runs" '^WARN test= runs one named test .*no test_all=' "$out"
out="$(WARMD_BASE=1 "$WARMD" test test_err 2>&1)"; rc=$?
expect "test_fail: a SCRIPT ERROR after exit 0 is red" 'a line matches test_fail: SCRIPT ERROR' "$out"
[ $rc != 0 ] && echo "ok   and the exit code says red" || { echo "FAIL test_err exit 0"; fails=$((fails+1)); }
out="$(WARMD_BASE=1 "$WARMD" test test_cut 2>&1)"
expect "test_ok: a run without its summary line is red" 'no line matches test_ok=' "$out"

# ---- problem 4: a test_alone test holds every heavy slot; while a slot is held by another run it waits ----
mkdir -p "$XDG_CACHE_HOME/warmd/slots/1"; sleep 60 & held=$!; echo "$held" > "$XDG_CACHE_HOME/warmd/slots/1/pid"; echo "other test" > "$XDG_CACHE_HOME/warmd/slots/1/what"
(WARMD_BASE=1 WARMD_QUEUE_POLL=1 timeout 100 "$WARMD" test test_ui_perf > "$TMP/alone.out" 2>&1) & ar=$!
for _ in $(seq 100); do grep -q 'runs alone, waits for all 2 heavy slots' "$TMP/alone.out" 2>/dev/null && break; sleep 0.3; done
expect "a test_alone test waits for every heavy slot and names the holder" 'queued: runs alone, waits for all 2 heavy slots: .*other test' "$(cat "$TMP/alone.out")"
[ ! -f "$S/held" ] && echo "ok   it has not started while another run holds a slot" || { echo "FAIL alone test started early"; fails=$((fails+1)); }
kill "$held" 2>/dev/null; wait "$ar"
expect "once the slot is free it runs" '^OK .*test test_ui_perf' "$(cat "$TMP/alone.out")"
[ "$(cat "$S/held" 2>/dev/null)" = 2 ] && echo "ok   it ran holding both heavy slots" || { echo "FAIL slots held while alone: $(cat "$S/held" 2>/dev/null)"; fails=$((fails+1)); }
[ -z "$(ls "$XDG_CACHE_HOME/warmd/slots" 2>/dev/null | grep '^[0-9]')" ] && [ ! -d "$XDG_CACHE_HOME/warmd/slots.alone" ] && echo "ok   every slot is free again after it" || { echo "FAIL slots left: $(ls -a "$XDG_CACHE_HOME/warmd/slots")"; fails=$((fails+1)); }

# ---- problems 2 and 3: the merge gate takes its tests from gate_tests=, --gate-tests and Done when; assets import first ----
printf 'gate_tests=test_a\n' >> warmd.conf; git commit -qam "gate tests"
git checkout -q -b warmd/sound
echo new-sound > art/shot.ogg; printf 'extends Node\n# green\n' > tests/test_sound.gd
git add -A; git commit -qm "new shot sound"; git checkout -q main
mkdir -p .warmd/tasks; printf 'Task sound.\nGoal: louder shot\nDone when: neuer tests/test_sound.gd grün, ein Lauf test_a grün, test_nofile bleibt\n' > .warmd/tasks/sound.md
: > "$S/runs"; rm -f "$S/imports"
out="$("$WARMD" merge warmd/sound 2>&1)"; rc=$?
expect "the gate runs gate_tests= plus the tests the task's Done when names" '^\(gate tests: test_a test_sound\)$' "$out"
expect "a changed sound is imported before the gate" '^\(1 changed asset \(shot\.ogg\): stale in \.godot/imported: imported before the gate\)$' "$out"
[ "$(count "$S/imports")" = 1 ] && echo "ok   one import" || { echo "FAIL imports: $(count "$S/imports")"; fails=$((fails+1)); }
expect "the gate is green and merges" '^OK .*merged warmd/sound' "$out"
expect "it names how many gate tests were green" '^OK gate tests: 2 green' "$out"
[ $rc = 0 ] && grep -qx 'test_sound.gd' "$S/runs" && echo "ok   the Done when test ran" || { echo "FAIL rc=$rc runs: $(cat "$S/runs")"; fails=$((fails+1)); }

git checkout -q -b warmd/code; printf 'extends Node\n# changed\n' > tests/test_c.gd; git commit -qam code; git checkout -q main
before="$(git rev-parse HEAD)"; rm -f "$S/imports"
git checkout -q -b warmd/break; printf 'extends Node\n# red now\n' > tests/test_c.gd; git commit -qam "break test_c"; git checkout -q main
: > "$S/runs"
out="$("$WARMD" merge warmd/break --gate-tests test_red,test_c 2>&1)"; rc=$?
expect "--gate-tests adds to the list" '^\(gate tests: test_red test_c test_a\)$' "$out"
refute "no asset changed: no import" 'imported before the gate' "$out"
expect "the red tests run once on the state before the merge" 'running .*test_c.* once on [0-9a-f]+, the state before this merge' "$out"
expect "a test this merge turned red is named" 'FAIL merge warmd/break: .*gate test test_c' "$out"
expect "a test red before the merge already is not counted" 'red before this merge already, not counted: test_red' "$out"
[ $rc != 0 ] && [ "$(git rev-parse HEAD)" = "$before" ] && echo "ok   and the merge is rolled back" || { echo "FAIL rc=$rc, HEAD moved"; fails=$((fails+1)); }
[ "$(git status --porcelain -uno)" = "" ] && echo "ok   the checkout is clean after the base run" || { echo "FAIL checkout dirty: $(git status --porcelain -uno)"; fails=$((fails+1)); }
: > "$S/runs"
out="$("$WARMD" merge warmd/code --gate-tests test_red 2>&1)"; rc=$?
expect "only a test red before the merge already: WARN, the merge goes on" '^WARN gate tests red before this merge already, same reason, not counted: test_red' "$out"
[ $rc = 0 ] && expect "merged" '^OK .*merged warmd/code' "$out" || { echo "FAIL merge with an old red rc=$rc: $(echo "$out" | tail -3)"; fails=$((fails+1)); }
refute "the base result is remembered per base commit: no second base run" 'once on [0-9a-f]+, the state before' "$out"
git reset -q --hard "$before"

# ---- problem 4 in the gate: a red test_alone test runs once more alone, green then: red only under load ----
touch "$S/flaky"
out="$("$WARMD" merge warmd/code --gate-tests test_ui_perf 2>&1)"; rc=$?
expect "a red test_alone gate test runs once more alone, green then: red only under load, not a plain FAIL" '^WARN gate test test_ui_perf red only under load: green when run alone' "$out"
expect "the warning quotes the runner's own red line" 'red before: FAIL  test_ui_perf::test_frame  0\.78 ms' "$out"
[ $rc = 0 ] && expect "and the merge goes on" '^OK .*merged warmd/code' "$out" || { echo "FAIL flaky alone merge rc=$rc: $(echo "$out" | tail -3)"; fails=$((fails+1)); }

# ---- the generic adapter: {test} in test= ----
P="$TMP/plain"; mkdir -p "$P"; cd "$P" || exit 1
git init -q -b main .; git config user.name t; git config user.email t@example.com
printf 'test=ONLY={test} sh -c '"'"'echo only=$ONLY'"'"'\n' > warmd.conf; printf '.warmd\n' > .gitignore; git add -A; git commit -qm init
out="$(WARMD_BASE=1 WARMD_NOCACHE=1 "$WARMD" test 'a b' 2>&1; tr -d '\r' < .warmd/run/last.log)"
expect "generic test= with {test} gets the name as one word" '^only=a b$' "$out"

cd "$HERE" || exit 1
rm -rf "$TMP" 2>/dev/null
echo; [ $fails = 0 ] && echo "gate: all green" || echo "gate: $fails failed"
exit $fails
