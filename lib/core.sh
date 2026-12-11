# Project detection, config, bounded output, green cache, machine-wide queue, affected tests, code map.
printf -v T0 '%(%s)T' -1
secs() { local n; printf -v n '%(%s)T' -1; echo $(( n - T0 )); }
TIMEOUT="${WARMD_TIMEOUT:-900}"
CACHE_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/warmd"
LOCK=""; SLOT=""; JOBLOCK=""; MERGELOCK=""; RUNMARK=""
PARENT_PID="$PPID"
# What a long run waits for: phase <line> sets it (WAIT slot 2/2 busy: a, b / WAIT RAM ... / RUN test ...), a ticker
# started by phase_start prints it once when it has lasted WARMD_PHASE_SAY seconds (default 30, 0 = never). A test that
# sat silent for 400 s in a queue or an import now says why. Without phase_start, phase costs one test and nothing else.
PHASE_FILE=""; PHASE_PID=""
phase() {
  [ -n "$PHASE_FILE" ] || return 0
  local now; printf -v now '%(%s)T' -1
  printf '%s %s\n' "$now" "$*" > "$PHASE_FILE" 2>/dev/null; return 0
}
phase_start() { # first phase line
  [ -z "$PHASE_FILE" ] && [ "${WARMD_PHASE_SAY:-30}" -gt 0 ] 2>/dev/null || return 0
  PHASE_FILE="${TMPDIR:-/tmp}/warmd-phase-$$"; phase "$*"
  local me=$$ say="${WARMD_PHASE_SAY:-30}"
  # One subshell per run, builtins inside (nap reads with a timeout): no program start while it waits.
  ( t=""; p=""; now=""; said=""
    while nap 2; do
      shell_alive "$me" && [ -f "$PHASE_FILE" ] || exit 0
      { read -r t p < "$PHASE_FILE"; } 2>/dev/null || continue
      [ "$t $p" = "$said" ] && continue
      printf -v now '%(%s)T' -1
      [ $(( now - t )) -ge "$say" ] || continue
      echo "$p ($(( now - t ))s)"; said="$t $p"
    done ) &
  PHASE_PID=$!
}
phase_stop() {
  [ -n "$PHASE_PID" ] && kill "$PHASE_PID" 2>/dev/null
  [ -n "$PHASE_FILE" ] && rm -f "$PHASE_FILE"
  PHASE_PID=""; PHASE_FILE=""; return 0
}
on_exit() {
  local rc=$?
  # An exit deep inside a cached run (a refusal in the engine start) skipped the cat of its output: say it now, with reason and log
  if [ -n "${CACHED_OUT:-}" ] && [ -f "$CACHED_OUT" ]; then
    {   # stderr: stdout still goes to the file here. No saved stdout fd: a daemon started inside would inherit it and hold the caller's pipe open
      cat "$CACHED_OUT"
      if [ "$rc" != 0 ] && [ "${END_SAID:-0}" != 1 ]; then
        local lg="" c; for c in "$RUN/warmd-daemon.log" "$RUN/daemon.log" "$RUN/last.log"; do [ -f "$c" ] && { [ -z "$lg" ] || [ "$c" -nt "$lg" ]; } && lg="$c"; done
        echo "FAIL warmd ${CMD:-run} ended with exit $rc$( [ -n "$lg" ] && echo ", log: $(native_path "$lg")")"
      fi
    } >&2
    rm -f "$CACHED_OUT"; END_SAID=1
  fi
  # build, check and test always close with OK or FAIL: an agent that pipes through tail loses the exit code, never the verdict
  case "${CMD:-}" in build|check|test) [ "$rc" != 0 ] && [ "${END_SAID:-0}" != 1 ] && echo "FAIL $(secs)s ${CMD}: exit $rc, cause above";; esac
  # Exit code of the last warmd test or check, for every adapter: auto_stop reads it to see a red run behind an ok text
  case "${CMD:-}" in test|check) [ -n "${RUN:-}" ] && mkdir -p "$RUN" 2>/dev/null && echo "$rc $CMD" > "$RUN/last.rc" 2>/dev/null;; esac
  [ -n "$LOCK" ] && rmdir "$LOCK" 2>/dev/null
  [ -n "$SLOT" ] && rm -rf "$SLOT"
  [ -n "${QTICKET:-}" ] && rm -f "$QTICKET"
  local s; for s in ${ALONE_SLOTS:-}; do rm -rf "$s"; done   # a test that ran alone held every heavy slot
  [ -n "${ALONE_LOCK:-}" ] && rm -rf "$ALONE_LOCK"
  [ -n "${GFXSLOT:-}" ] && rm -rf "$GFXSLOT"
  [ -n "$JOBLOCK" ] && rm -rf "$JOBLOCK"
  [ -n "$MERGELOCK" ] && rm -f "$MERGELOCK" "$MERGELOCK.win"
  [ -n "$RUNMARK" ] && rm -f "$RUNMARK"
  phase_stop
  rm -f "${TMPDIR:-/tmp}/warmd-procs-$$" 2>/dev/null
  return 0
}
# A heavy run marks itself in .warmd/run/active/<pid> (content: Windows pid or -, command) while it lives.
# An agent that ends its turn while its own warmd test runs in the background keeps its engine (warmd stop --idle),
# and warmd watch counts its worktree as working.
run_mark() {
  mkdir -p "$RUN/active" 2>/dev/null || return 0
  local w=""; [ -r "/proc/$$/winpid" ] && read -r w < "/proc/$$/winpid"
  proc_start_r $$; w="${w:--}${REPLY:+:$REPLY}"
  echo "$w $CMD" > "$RUN/active/$$" 2>/dev/null && RUNMARK="$RUN/active/$$"
  queue_done
}
# run_active <state dir>: prints "<pid> <command>" of a live run there, returns 1 when none. Marks of dead runs go.
# A job started through Win32_Process.Create may not see this shell's msys pids: the Windows pid decides then.
run_active() {
  local f pid w c s
  for f in "$1"/run/active/*; do
    [ -f "$f" ] || continue
    pid="${f##*/}"; w=""; c=""; read -r w c < "$f" 2>/dev/null
    s=""; case "$w" in *:*) s="${w#*:}"; w="${w%%:*}";; esac
    [ "$pid" = "$$" ] && continue
    if shell_alive "$pid"; then run_mark_owner "$pid" "$s" && { echo "$pid ${c:-run}"; return 0; }
    # A run killed hard (a tool's time limit) never ran on_exit, and Windows hands its pid to the next process at once:
    # a Windows pid alone counts only while the mark is younger than the run's time limit plus 10 minutes.
    elif [ -n "$w" ] && [ "$w" != - ] && [ -z "$(find "$f" -mmin +$(( (TIMEOUT + 600) / 60 )) 2>/dev/null)" ] && pid_alive "$w"; then echo "$pid ${c:-run}"; return 0; fi
    rm -f "$f"
  done
  return 1
}
# proc_start_r <pid>: REPLY = the start time of the process from /proc/<pid>/stat (clock ticks after boot), a builtin read.
# The mark keeps it next to the Windows pid ("<winpid>:<start> <command>"): a live pid with another start time is a
# reused pid, the warmd that wrote the mark is gone. A mark without it (older warmd) or no /proc counts as the owner.
proc_start_r() {
  REPLY=""; local s=""
  { read -r s < "/proc/$1/stat"; } 2>/dev/null || return 1
  s="${s##*) }"; set -f; set -- $s; set +f
  REPLY="${20:-}"; [ -n "$REPLY" ]
}
run_mark_owner() { # pid start-from-mark
  [ -n "$2" ] || return 0
  proc_start_r "$1" || return 0
  [ "$REPLY" = "$2" ]
}
# If the agent or shell that called us is gone, nobody reads the result: end and free the queue. WARMD_DETACHED=1 is for deliberate background use.
orphan_check() {
  [ "${WARMD_DETACHED:-0}" = 1 ] && return 0
  [ "$PARENT_PID" -le 1 ] && return 0   # started by a non-shell program, its pid is not visible from here
  shell_alive "$PARENT_PID" && return 0
  echo "FAIL caller is gone, stopping"; exit 3
}
# While a batch runs, agents belong in their worktrees. A run in the shared checkout collides with merges and costs a slot.
# The marker holds the worktrees of the batch, so a call from one of them passes. WARMD_BASE=1 is the deliberate way in.
batch_guard() {
  [ "${WARMD_BASE:-0}" = 1 ] || [ "${WARMD_IN_MERGE:-0}" = 1 ] && return 0
  [ -n "$GIT_ROOT" ] || return 0
  # A linked worktree (its .git is a file) is never the shared checkout, also one made by hand outside the batch
  [ -f "$GIT_ROOT/.git" ] && return 0
  local f; f="$(git -C "$PROJECT" rev-parse --path-format=absolute --git-common-dir)/warmd-batch"
  [ -f "$f" ] || return 0
  # Stale after 240 minutes, unless warmd watch saw agents work in that time: it touches warmd-batch-alive, never the marker,
  # whose mtime stays the batch start for wt_idle.
  if [ -n "$(find "$f" -mmin +240 2>/dev/null)" ] && { [ ! -f "$f-alive" ] || [ -n "$(find "$f-alive" -mmin +240 2>/dev/null)" ]; }; then
    rm -f "$f" "$f-alive"; return 0
  fi
  # Both spellings of the same folder pass (/c/x and C:/x), a marker written by hand or by a Windows tool must not lock out its own worktrees.
  grep -qxF -e "$GIT_ROOT" -e "$(native_path "$GIT_ROOT")" "$f" && return 0
  echo "FAIL a batch runs, this is the shared checkout. Work in the worktree from your task file: start every Bash call with cd \"<worktree>\" &&, the shell goes back here after each call. Ending the batch: warmd batch-done, on purpose here: WARMD_BASE=1"; exit 5
}

# batch_guard for the shared checkout only (a linked worktree has a .git file, the main checkout a folder): a worktree of an
# older batch or one made by hand still ends or hands off its own task. A builtin test, no program start.
shared_guard() { [ -n "$GIT_ROOT" ] && [ -d "$GIT_ROOT/.git" ] || return 0; batch_guard; }

# Changes during a merge end up in the merge. Only the merge's own checks may run here, everyone else gets a clear refusal.
merge_guard() {
  [ "${WARMD_IN_MERGE:-0}" = 1 ] && return 0
  local f="$STATE/merge.owner" owner
  if [ -f "$f" ]; then
    owner="$(cat "$f" 2>/dev/null)"
    # A merge started through Win32_Process.Create (hook_detach) may sit outside this shell's msys pid table: its Windows pid counts too
    if shell_alive "$owner" || { [ -s "$f.win" ] && pid_alive "$(cat "$f.win" 2>/dev/null)"; }; then echo "FAIL a merge is running in this checkout, work in your own worktree"; exit 4; fi
    rm -f "$f" "$f.win"
  fi
  batch_guard
}
trap on_exit EXIT
trap 'exit 130' INT TERM

kind_of() {
  local d="$1"
  if [ -f "$d/ProjectSettings/ProjectVersion.txt" ]; then echo unity
  elif [ -f "$d/project.godot" ]; then echo godot
  elif [ -f "$d/package.json" ] || [ -f "$d/index.html" ]; then echo web
  elif [ -f "$d/Cargo.toml" ]; then echo rust
  elif [ -f "$d/go.mod" ]; then echo go
  elif [ -f "$d/pyproject.toml" ] || [ -f "$d/setup.py" ] || [ -f "$d/requirements.txt" ]; then echo python
  elif compgen -G "$d/*.sln" >/dev/null || compgen -G "$d/*.slnx" >/dev/null || compgen -G "$d/*.csproj" >/dev/null; then echo dotnet
  fi
}

# A folder of the repo's own tooling (an editor extension, CI, docs) is never the project, even with a package.json in it.
tooling_dir() {
  case "/$1/" in */vscode/*|*/.vscode/*|*/.github/*|*/docs/*|*/tools/*|*/node_modules/*) return 0;; esac
  return 1
}
# A root that warmd already treats as the project: its own warmd.conf, or warmd state (.warmd/run, made only for a PROJECT;
# .warmd/ci.wait alone comes from warmd ship in any repo and says nothing).
anchored_root() { [ -f "$1/warmd.conf" ] || [ -d "$1/.warmd/run" ]; }
# Walks up to the git root, then one level down, so a Unity project in a subfolder of the repo is found too.
# WARMD_PROJECT always wins. A marker below an anchored git root wins only for an engine (unity, godot), a marker in a
# tooling folder never: warmd's own vscode/package.json took the warmd repo over as a web project.
detect_project() {
  local d k sub rel anchored=0
  d="${WARMD_PROJECT:-$PWD}"; d="$(cd "$d" && pwd)"
  # Toplevel and prefix in one call. The walk compares paths in the caller's spelling only: the root is the start folder
  # minus the prefix's depth, never git's absolute path, which can be spelled differently (8.3 C:/Users/RUNNER~1 against
  # git's C:/Users/runneradmin, /tmp against C:/.../Temp). PROJECT keeps the caller's spelling: editors started with it match.
  local top pre root=""; { IFS= read -r top; IFS= read -r pre; } < <(git -C "$d" rev-parse --show-toplevel --show-prefix 2>/dev/null)
  GIT_ROOT=""
  if [ -n "$top" ]; then
    GIT_ROOT="$(cd "${top%$'\r'}" && pwd)"; pre="${pre%$'\r'}"; pre="${pre%/}"
    root="$d"
    while [ -n "$pre" ]; do root="${root%/*}"; case "$pre" in */*) pre="${pre#*/}";; *) pre="";; esac; done
    [ -n "$root" ] || root=/
  fi
  PROJECT=""; KIND=""
  local start="$d" stop="$root"
  if [ -n "${WARMD_PROJECT:-}" ]; then
    PROJECT="$d"; KIND="$(kind_of "$d")"; KIND="${KIND:-none}"
  fi
  [ -n "$stop" ] && anchored_root "$stop" && anchored=1
  while [ -z "$PROJECT" ]; do
    k="$(kind_of "$d")"
    if [ -n "$k" ]; then
      rel="${d#"$stop"/}"
      if [ -z "$stop" ] || [ "$d" = "$stop" ] || [ "$rel" = "$d" ]; then PROJECT="$d"; KIND="$k"; break; fi
      if ! tooling_dir "$rel" && { [ $anchored = 0 ] || [ "$k" = unity ] || [ "$k" = godot ]; }; then PROJECT="$d"; KIND="$k"; break; fi
    fi
    [ "$d" = "$stop" ] && break
    [ "$d" = "$(dirname "$d")" ] && break
    d="$(dirname "$d")"
  done
  stop="${stop:-$start}"
  if [ -z "$PROJECT" ]; then
    for sub in "$stop"/*/; do
      sub="${sub%/}"; tooling_dir "${sub##*/}" && continue
      k="$(kind_of "$sub")"
      [ -n "$k" ] || continue
      [ $anchored = 1 ] && [ "$k" != unity ] && [ "$k" != godot ] && continue
      PROJECT="$sub"; KIND="$k"; break
    done
  fi
  if [ -z "$PROJECT" ]; then PROJECT="$stop"; KIND=none; fi
  case "$KIND" in unity|godot|web) ADAPTER="$KIND";; *) ADAPTER=generic;; esac
  STATE="$PROJECT/.warmd"
  RUN="$STATE/run"
  # The merge gate runs its tests as parallel warmd test processes in one checkout: each keeps its log and job files apart
  [ -n "${WARMD_RUN_SUB:-}" ] && RUN="$RUN/${WARMD_RUN_SUB//[^A-Za-z0-9_.-]/_}"
  mkdir -p "$RUN"
  [ -f "$STATE/.gitignore" ] || echo '*' > "$STATE/.gitignore"
  load_config
}

CFG_build=""; CFG_test=""; CFG_lint=""; CFG_dev=""; CFG_url=""; CFG_base=""; CFG_slots=""; CFG_idle_min=10
CFG_port_env=""; CFG_seed_links=""; CFG_gate=""; CFG_package_method=""; CFG_package_args=""; CFG_shot_method=""
CFG_floor=""; CFG_full=""; CFG_warm=0; CFG_cheap=haiku; CFG_mid=sonnet; CFG_top=opus
CFG_top_paths=''; CFG_top_words='architecture|race condition|concurrency|physics|netcode|security|root cause|crash'
CFG_mcp_words='roblox studio|mcp'; CFG_budget_cheap=40; CFG_budget_mid=100; CFG_budget_top=160
CFG_world_method=""; CFG_world_sources=""; CFG_world_outputs=""; CFG_gfx_tests=""
CFG_test_alone=""; CFG_test_fail=""; CFG_test_ok=""; CFG_test_all=""; CFG_gate_tests=""; CFG_push=""
load_config() {
  local f="$PROJECT/warmd.conf" k v line
  [ -f "$f" ] || return 0
  # Split at the first = by hand: read with IFS== drops one = at the end of the value (test=... ONLY= lost it)
  while IFS= read -r line || [ -n "$line" ]; do
    k="${line%%=*}"; [ "$k" = "$line" ] && continue; v="${line#*=}"
    k="${k//[[:space:]]/}"
    case "$k" in ''|\#*) continue;; esac
    case "$k" in *[!a-z_]*) continue;; esac
    v="${v%$'\r'}"; v="${v#\"}"; v="${v%\"}"
    printf -v "CFG_$k" '%s' "$v"
  done < "$f"
}

base_branch() {
  # WARMD_BASE_BRANCH: the automatic merge names the base of the shared checkout, a base worktree without its own warmd.conf agrees
  if [ -n "${WARMD_BASE_BRANCH:-}" ]; then echo "$WARMD_BASE_BRANCH"; return; fi
  if [ -n "$CFG_base" ]; then echo "$CFG_base"; return; fi
  local b; b="$(git -C "$PROJECT" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)"
  b="${b#origin/}"
  [ -n "$b" ] && { echo "$b"; return; }
  git -C "$PROJECT" rev-parse -q --verify main >/dev/null 2>&1 && { echo main; return; }
  echo master
}

# run_bounded <label> <cmd...>: agents see one line on success, the error lines on failure, the rest stays in .warmd/last.log
run_bounded() {
  local label="$1" rc t; shift
  [ -z "$PHASE_FILE" ] || phase "RUN $label: $(native_path "$RUN/last.log")"
  t="$(now_ms)"
  "$@" > "$RUN/last.log" 2>&1; rc=$?
  # Real (uncached) full suite: its time lets warmd check pick the full suite when that is cheaper than build plus selection
  [ "$label" = test ] && [ "${FULL_RUN:-0}" = 1 ] && echo $(( $(now_ms) - t )) > "$STATE/full.ms" 2>/dev/null
  if [ $rc = 0 ]; then echo "OK $(secs)s $label"; return 0; fi
  echo "FAIL $(secs)s $label (full log: $(native_path "$RUN/last.log"))"
  summarize_errors "$RUN/last.log"
  return "$rc"
}
summarize_errors() {
  [ -n "$(type -t digest_log)" ] || . "$WARMD_HOME/lib/digest.sh"
  digest_log "$1" && return 0
  sed 's/\x1b\[[0-9;]*[A-Za-z]//g' "$1" | grep -aiE 'error|fail|panic|traceback|assert|expected|✗|×|exception' | awk '!seen[$0]++' | cut -c1-200 | head -13 | grep -a . \
    || { tail -13 "$1" | cut -c1-200; }   # -a: a log with a NUL or CR byte said "Binary file (standard input) matches" instead of its lines
}

# Two git calls (tree, file list) and two sha1sum calls (all changed files in chunks, then the lot). Names are part of the key, so a deleted or renamed file changes it too.
code_key() {
  local top="${GIT_ROOT:-}" tree list f k i
  local -a files=() have=()
  [ -n "$top" ] || return 1
  tree="$(git -C "$top" rev-parse 'HEAD^{tree}' 2>/dev/null)"
  list="$(git -C "$top" ls-files -mo --exclude-standard)"
  list="${list//$'\r'/}"
  [ -z "$list" ] || mapfile -t files <<< "$list"
  for f in "${files[@]}"; do [ -f "$top/$f" ] && have+=("$f"); done
  # export_presets.cfg is often git-ignored but changes an export: hashed by its path below the root, the same in every worktree
  f="${PROJECT:-$top}/export_presets.cfg"; [ -f "$f" ] && have+=("${f#"$top"/}")
  k="$(cd "$top" && {
    echo "$tree"; echo "$list"; engine_key
    for (( i = 0; i < ${#have[@]}; i += 100 )); do
      { sha1sum -- "${have[@]:i:100}" 2>/dev/null || shasum -- "${have[@]:i:100}"; }
    done
  } | { sha1sum 2>/dev/null || shasum; })"
  echo "${k:0:20}"
}
# Part of code_key: what decides a result besides the code. A git-ignored engine binary next to project.godot or a new
# Unity editor changes no file, so the engine counts by size and mtime (not by path: the key stays the same across worktrees),
# Godot also by its --version, asked once per exe path+size+mtime and kept in $CACHE_ROOT/engine. Plus the warmd version and the env that changes results.
engine_key() {
  local exe="" st="" v="" m
  case "${KIND:-}" in
    godot) declare -F godot_exe >/dev/null && exe="$(godot_exe 2>/dev/null)";;
    unity) declare -F unity_exe >/dev/null && exe="$(unity_exe 2>/dev/null)"; v="${UNITY_VER:-}";;
  esac
  if [ -n "$exe" ] && [ -f "$exe" ]; then
    st="$(stat -c '%s %Y' -- "$exe" 2>/dev/null || stat -f '%z %m' -- "$exe" 2>/dev/null)"
    if [ "$KIND" = godot ]; then
      m="$CACHE_ROOT/engine/$(sha_of "$exe|$st")"
      if [ -f "$m" ]; then read -r v < "$m"
      else
        v="$(timeout 30 "$exe" --version 2>/dev/null | tr -d '\r' | grep -m1 .)"
        [ -n "$v" ] && mkdir -p "$CACHE_ROOT/engine" 2>/dev/null && echo "$v" > "$m"
      fi
    fi
  fi
  echo "engine ${KIND:-}|$v|$st|warmd ${WARMD_VERSION:-}|${WARMD_GODOT:-}|${WARMD_UNITY:-}|gfx ${WARMD_GFX:-}|window ${WARMD_WINDOW:-}|full ${WARMD_FULL:-}"
}
sha_of() { local k; k="$(printf '%s' "$1" | { sha1sum 2>/dev/null || shasum; })"; echo "${k:0:12}"; }

# A green run stays green until the code changes, across all worktrees (7 days).
# A red verdict stays 2 hours under the same key: the same call on the same state answers at once with the cause and the saved log.
# Only a real test or compile verdict is kept: no timeout, kill or signal (exit 124 and up), no missing engine, RAM, queue or crash.
RED_MIN=120
RED_ENV='timeout|timed out|not found|killed|out of memory|(^|[^a-z])ram([^a-z]|$)|queued|caller is gone|another unity|not ready|ended without a result|crash|0xc0000|refus|licen[cs]e|disk|blocked|still runs|hung|after success output'
red_hit() { # <red file>: prints the cached red and returns its rc, 255 when there is none or it is older than RED_MIN
  local r="$1" rc=0 at=0 line="" now c
  [ -f "$r" ] || return 255
  { read -r rc at; read -r line; } < "$r"
  printf -v now '%(%s)T' -1
  [ $(( now - at )) -lt $(( RED_MIN * 60 )) ] 2>/dev/null && [ "$rc" -gt 0 ] 2>/dev/null || { rm -f "$r" "$r.log"; return 255; }
  while IFS= read -r c; do [[ $c == "---- "* ]] && break; printf '%s\n' "$c"; done < "$r.log" 2>/dev/null
  echo "RED cached, code unchanged: $line. Change code first. Log: $(native_path "$r.log")"
  return "$rc"
}
red_keep() { # <red file> <rc> <stdout file> <start marker>: keeps a real red verdict with the newest run log
  local r="$1" rc="$2" out="$3" mark="$4" lg="" c now
  [ "$rc" -lt 124 ] 2>/dev/null || return 0
  grep -qiE "$RED_ENV" "$out" && return 0
  for c in "$RUN/last.log" "$RUN/warmd-daemon.log" "$RUN/daemon.log" "$RUN/result.txt"; do
    [ -f "$c" ] && ! [ "$c" -ot "$mark" ] && { [ -z "$lg" ] || [ "$c" -nt "$lg" ]; } && lg="$c"
  done
  mkdir -p "${r%/*}" 2>/dev/null || return 0
  printf -v now '%(%s)T' -1
  { cat "$out"; echo "---- $(native_path "${lg:-$out}")"; [ -n "$lg" ] && tail -n 3000 "$lg"; } > "$r.log"
  { echo "$rc $now"; tail -1 "$out" | cut -c1-120; } > "$r"
  find "${r%/*}" -type f -mmin +"$RED_MIN" -delete 2>/dev/null
}
cached() {
  local what="$1" key f r tmp rc line; shift
  key="$(code_key)" || { slot_now; "$@"; return $?; }
  f="$CACHE_ROOT/green/${key}_$(sha_of "$KIND|$what")"; r="$CACHE_ROOT/red/${f##*/}"
  if [ "${WARMD_NOCACHE:-0}" != 1 ]; then
    if [ -f "$f" ]; then read -r line < "$f"; echo "OK cached, code unchanged: $line"; return 0; fi
    if [ "${ALONE_RUN:-0}" != 1 ]; then red_hit "$r"; rc=$?; [ $rc != 255 ] && return $rc; fi
  fi
  slot_now
  tmp="$(mktemp)"; : > "$tmp.t"; CACHED_OUT="$tmp"; "$@" > "$tmp"; rc=$?; CACHED_OUT=""; cat "$tmp"
  if [ $rc = 0 ]; then
    rm -f "$r" "$r.log"
    mkdir -p "$CACHE_ROOT/green"; tail -1 "$tmp" | cut -c1-120 > "$f"
    find "$CACHE_ROOT/green" -type f -mtime +7 -delete 2>/dev/null
  else
    # A test_alone test is load-sensitive by its own mark: its red is never kept, the next run measures again
    rm -f "$f"; [ "${ALONE_RUN:-0}" = 1 ] || red_keep "$r" "$rc" "$tmp" "$tmp.t"
  fi
  rm -f "$tmp" "$tmp.t"; return $rc
}

# test_alone=<regex> in warmd.conf: tests whose names match are timing-sensitive (a frame time limit, a scenario on the
# wall clock). They run with no other heavy warmd run on the machine: the run takes every heavy slot (slot_take_alone).
ALONE_RUN=0
test_is_alone() { [ -n "${CFG_test_alone:-}" ] && [[ ${1:-} =~ $CFG_test_alone ]]; }
# test_names_r <filter>: the names in a filter as warmd check and the merge gate pass them ("(a|b)", "a,b", "tests/a.gd b"),
# one per word in REPLY, without folder and .gd
test_names_r() {
  local w s="${1//[|,()]/ }" out=""
  for w in $s; do w="${w##*/}"; w="${w%.gd}"; [ -n "$w" ] && case " $out " in *" $w "*) ;; *) out="${out:+$out }$w";; esac; done
  REPLY="$out"
}
# test_verdict <output file> <rc>: test_fail=<regex> makes a matching output line red, also after exit 0 (a runner that
# counts a SCRIPT ERROR as a pass); test_ok=<regex> needs a matching line (a runner that died before its summary).
# Prints the reason and returns 1 when the output turns the exit red, else returns <rc>.
test_verdict() {
  local hit
  [ "$2" = 0 ] || return "$2"
  if [ -n "${CFG_test_fail:-}" ] && hit="$(tr -d '\r' < "$1" | grep -aE -m1 -- "$CFG_test_fail")"; then
    echo "FAIL exit 0, but a line matches test_fail: $(printf '%s' "$hit" | cut -c1-160)"; return 1
  fi
  if [ -n "${CFG_test_ok:-}" ] && ! tr -d '\r' < "$1" | grep -aqE -- "$CFG_test_ok"; then
    echo "FAIL exit 0, but no line matches test_ok=$CFG_test_ok: the runner ended before its summary"; return 1
  fi
  return 0
}

# Queue: at most <slots> heavy runs per machine across all projects. A slot is a directory (mkdir is atomic) holding the owner pid, dead owners expire.
slots_max() { tune_slots; }
# Each place also names who holds it (slot/what: worktree folder and command), so a queued run says whom it waits for.
slot_who() { local w="${GIT_ROOT:-${PROJECT:-$PWD}}"; printf '%s %s\n' "${w##*/}" "${CMD:-run}"; }
slot_holders() { # dir count -> REPLY = "a test, b run" of the live places, builtins only
  local i w="" out=""
  for (( i = 1; i <= $2; i++ )); do
    [ -d "$1/$i" ] || continue
    w=""; { read -r w < "$1/$i/what"; } 2>/dev/null
    out="${out:+$out, }${w:-?}"
  done
  REPLY="${out:-none}"
}
slot_try() {
  [ -n "$SLOT" ] && return 0
  local i n holder dir="$CACHE_ROOT/slots"
  n="$(slots_max)"
  for (( i = 1; i <= n; i++ )); do
    if mkdir "$dir/$i" 2>/dev/null; then echo "$$" > "$dir/$i/pid"; slot_who > "$dir/$i/what"; SLOT="$dir/$i"; return 0; fi
    [ -d "$dir" ] || { mkdir -p "$dir"; i=$((i - 1)); continue; }
    holder=""; read -r holder 2>/dev/null < "$dir/$i/pid"
    if [ -n "$holder" ]; then shell_alive "$holder" || rm -rf "${dir:?}/$i"
    elif [ -n "$(find "$dir/$i" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then rm -rf "${dir:?}/$i"; fi
  done
  return 1
}
# While SLOT_LAZY=1 (warmd test) the slot is only taken when the test really runs, a cache hit never queues. cached() ends the lazy mode.
SLOT_LAZY=0
slot_now() { SLOT_LAZY=0; slot_take; }
slot_take() {
  [ "$SLOT_LAZY" = 1 ] && return 0
  if [ "${ALONE_RUN:-0}" = 1 ]; then slot_take_alone; slot_port; return 0; fi
  slot_queue_r; [ "$REPLY" = 0 ] && slot_try && { slot_port; return 0; }
  local sn q="$CACHE_ROOT/slots.queue"; sn="$(slots_max)"
  # First come, first served: a ticket per waiting run, only the oldest live one takes a slot that comes free. Each waiter
  # polled on its own before, and a run queued at 14:26 starved for over 50 minutes while later ones went first.
  mkdir -p "$q"; QTICKET="$q/$(now_ms)-$$"; : > "$QTICKET"
  echo "(queued: $sn heavy runs active)"; slot_holders "$CACHE_ROOT/slots" "$sn"; queue_mark "slot $sn/$sn busy: $REPLY"
  until slot_queue_r && [ "$REPLY" = 0 ] && slot_maybe_free "$CACHE_ROOT/slots" "$sn" && slot_try; do nap "${WARMD_QUEUE_POLL:-5}"; orphan_check; done
  rm -f "$QTICKET"; QTICKET=""
  queue_done; echo "(slot free after $(secs)s)"; slot_port
}
# slot_queue_r: REPLY = how many live waiting runs are ahead of this one (all of them while this one has no ticket).
# A ticket whose shell is gone (killed while it waited) is removed.
QTICKET=""
slot_queue_r() {
  local t p n=0 q="$CACHE_ROOT/slots.queue"
  for t in "$q"/*; do
    [ -f "$t" ] || continue
    [ "$t" = "$QTICKET" ] && break   # the glob is sorted: every ticket after this one came later
    p="${t##*-}"
    if [ "$p" != "$$" ] && ! shell_alive "$p"; then rm -f "$t"; continue; fi
    n=$((n + 1))
  done
  REPLY=$n
}
# Parallel runs in different worktrees must not share a network port (a PlayMode test that binds UDP 7790 twice is red).
# test_port_env=<NAME> in warmd.conf: every heavy run gets its own port, test_port_base (default 7930) plus its slot number,
# unique on the machine while the slot is held. Exported for the run, and handed to the Unity daemon with every job.
TEST_PORT=""
slot_port() {
  [ -n "${CFG_test_port_env:-}" ] && [ -n "$SLOT" ] || return 0
  local n="${SLOT##*/}"; [[ $n =~ ^[0-9]+$ ]] || return 0
  [[ $CFG_test_port_env =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
  TEST_PORT=$(( ${CFG_test_port_base:-7930} + n ))
  export "$CFG_test_port_env=$TEST_PORT"
}

changed_files() {
  [ -n "$GIT_ROOT" ] || return 0
  local base mb; base="$(base_branch)"
  # warmd merge of several branches commits each one: its gate compares with the commit before the first (WARMD_DIFF_BASE)
  if [ -n "${WARMD_DIFF_BASE:-}" ]; then mb="$WARMD_DIFF_BASE"; else mb="$(git -C "$GIT_ROOT" merge-base HEAD "$base" 2>/dev/null || git -C "$GIT_ROOT" rev-parse HEAD 2>/dev/null)"; fi
  # Unity leaves Assets/InitTestScene<guid>.unity behind when a PlayMode run dies: generated, never a change.
  { [ -n "$mb" ] && git -C "$GIT_ROOT" diff --name-only "$mb" 2>/dev/null; git -C "$GIT_ROOT" ls-files -o --exclude-standard; } | tr -d '\r' \
    | grep -vE '(^|/)InitTestScene[0-9a-fA-F-]+\.unity(\.meta)?$|(^|/)__pycache__/|\.py[co]$|(^|/)\.DS_Store$|(^|/)Thumbs\.db$|(^|/)desktop\.ini$|\.sw[op]$|~$' | sort -u   # caches and editor droppings are no change
}

# Names of changed source files, as an alternation: lib/foo_bar.ts -> foo_bar. Partial files (Ship.Net.cs) count as Ship.
changed_names() { changed_files | grep -E "$1" | sed 's#.*/##; s/\.[^.]*$//; s/\..*$//' | sort -u | paste -sd'|' -; }

# shellcheck disable=SC2120  # check calls it without a filter on purpose: that is the full suite
run_tests() { merge_guard; SLOT_LAZY=1; FULL_RUN=0; [ -z "${1:-}" ] && FULL_RUN=1; TEST_ASKED="${1:-}"; a_test "$@"; local rc=$?; SLOT_LAZY=0; FULL_RUN=0; TEST_ASKED=""; run_log test "$*" "$rc"; return $rc; }
# Every test and check leaves a line in .warmd/run/runs.log: time, commit, exit code, command, filter. warmd handoff copies the
# green ones of the current commit into the note, so a successor trusts the record instead of the last agent's memory.
run_log() { # command args rc
  [ -n "${RUN:-}" ] && [ -d "$RUN" ] || return 0
  local sha; sha="$(git -C "$PROJECT" rev-parse --short HEAD 2>/dev/null)" || sha=-
  printf '%s\t%s\t%s\t%s\t%s\n' "$(date '+%F %T')" "$sha" "$3" "$1" "${2:-all}" >> "$RUN/runs.log" 2>/dev/null
  [ "$(wc -l < "$RUN/runs.log" 2>/dev/null)" -gt 200 ] 2>/dev/null && { tail -n 100 "$RUN/runs.log" > "$RUN/runs.log.tmp" && mv -f "$RUN/runs.log.tmp" "$RUN/runs.log"; }
  return 0
}

# Build, then only the affected tests. On a small suite that costs more than the plain run: when the last full suite
# (full.ms) was faster than the last selective check (check.ms), check runs the full suite instead and stays under it.
run_check() {
  merge_guard
  local full chk t rc
  full="$(cat "$STATE/full.ms" 2>/dev/null)"; chk="$(cat "$STATE/check.ms" 2>/dev/null)"
  if [ "${WARMD_SELECT:-0}" != 1 ] && [ -n "$full" ] && [ -n "$chk" ] && [ "$full" -lt "$chk" ] 2>/dev/null; then
    echo "(running all tests: the full suite took ${full}ms, build plus selection ${chk}ms)"
    run_tests; return
  fi
  t="$(now_ms)"; : > "$RUN/check.start" 2>/dev/null; CACHE_HIT=0
  a_build || { echo "FAIL $(secs)s check: build red"; return 1; }
  a_check; rc=$?
  run_log check "affected" "$rc"
  echo $(( $(now_ms) - t )) > "$STATE/check.ms" 2>/dev/null
  check_line "$rc"
  return $rc
}
# The last line of every check, also on a cache hit or with no test touched: green has to be visible to be believed.
check_line() { # rc
  local sum=""
  END_SAID=1
  if [ "$1" != 0 ]; then echo "FAIL $(secs)s check: exit $1, cause above"; return; fi
  [ "$RUN/result.txt" -nt "$RUN/check.start" ] && sum="$(sed -n 2p "$RUN/result.txt" 2>/dev/null | tr -d '\r' | cut -c1-80)"
  [ -z "$sum" ] && [ "$RUN/last.log" -nt "$RUN/check.start" ] && sum="tests green"
  [ "${CACHE_HIT:-0}" = 1 ] && sum="${sum:+$sum, }green from the cache"
  echo "OK $(secs)s check: compiled, ${sum:-no tests affected}"
}

# ---- package_dir: one player folder per project, overwritten in place ----
# REPLY = the absolute package_dir of warmd.conf (relative to the project), 1 when it is not set
package_out() {
  REPLY="${CFG_package_dir:-}"; [ -n "$REPLY" ] || return 1
  case "$REPLY" in /*|[A-Za-z]:*) ;; *) REPLY="$PROJECT/$REPLY";; esac
  REPLY="${REPLY%/}"; return 0
}
# package_state: 0 when a merge is followed by a player build, PACKAGE_DIR = its folder. 1 otherwise, REPLY = why (empty
# for an adapter without players). Without package_dir no player is ever built: merge and doctor say so instead of nothing.
package_state() {
  REPLY=""; PACKAGE_DIR=""
  [ "$ADAPTER" = unity ] || return 1
  package_out || { REPLY="WARN no package_dir in warmd.conf: no player is built after a merge. Set package_dir=<folder> and package_method=Namespace.Class.Method"; return 1; }
  PACKAGE_DIR="$REPLY"; REPLY=""
  [ -n "$CFG_package_method" ] || { REPLY="WARN package_dir is set, package_method is not: no player is built after a merge. Set package_method=Namespace.Class.Method in warmd.conf"; return 1; }
  return 0
}
# package_busy <dir>: REPLY = the program in <dir> that runs right now. A running program cannot be opened for writing
# (Windows: sharing violation, Linux: text file busy), so the check is one builtin open per file, no process list.
package_busy() {
  local f; REPLY=""
  for f in "$1"/*.exe "$1"/*.x86_64 ${CFG_package_exe:+"$1/$CFG_package_exe"}; do
    [ -f "$f" ] || continue
    { : >> "$f"; } 2>/dev/null || { REPLY="${f##*/}"; return 0; }
  done
  return 1
}
# package_wait_free <dir>: while the player runs from <dir>, wait for it to close, said in one line, polled with nap.
# Nothing is written elsewhere instead. WARMD_PACKAGE_WAIT seconds at most (default 43200), then FAIL.
package_wait_free() {
  package_busy "$1" || return 0
  local n=0 max="${WARMD_PACKAGE_WAIT:-43200}" poll="${WARMD_PACKAGE_POLL:-10}"
  echo "WAIT $REPLY runs from $(native_path "$1"), the package starts when it is closed"
  queue_mark
  while package_busy "$1"; do
    nap "$poll"; n=$((n + poll))
    [ $n -ge "$max" ] && { echo "FAIL $(secs)s package: $REPLY still runs after ${max}s, nothing built"; return 1; }
  done
  queue_done; return 0
}
# package_has_player <dir>: the method wrote into <dir> during this run (stamp package.start)
package_has_player() { [ -n "$(find "$1" -maxdepth 2 -type f -newer "$RUN/package.start" -print -quit 2>/dev/null)" ]; }

# Reproducible proof on your own project: cold, warm and cached, plus what an agent has to read.
run_bench() {
  local self="$WARMD_HOME/bin/warmd" s cold warm cached raw out
  timed() { s="$(now_ms)"; "$@" > "$RUN/bench.out" 2>&1; echo $(( $(now_ms) - s )); }
  a_stop > /dev/null 2>&1
  cold="$(WARMD_NOCACHE=1 timed bash "$self" test "$@")"
  warm="$(WARMD_NOCACHE=1 timed bash "$self" test "$@")"
  out="$(wc -c < "$RUN/bench.out" | tr -d ' ')"
  raw=""; [ -f "$RUN/last.log" ] && raw="$(wc -c < "$RUN/last.log" | tr -d ' ')"
  bash "$self" test "$@" > /dev/null 2>&1
  cached="$(timed bash "$self" test "$@")"
  {
    echo "warmd bench on $KIND"
    echo "cold    $cold ms"
    echo "warm    $warm ms, $(( (cold - warm) * 100 / (cold > 0 ? cold : 1) ))% faster"
    echo "cached  $cached ms, $(( (cold - cached) * 100 / (cold > 0 ? cold : 1) ))% faster"
    if [ -n "$raw" ] && [ "${raw:-0}" -gt "$out" ]; then echo "output  $raw bytes raw, $out bytes shown, $(( (raw - out) * 100 / raw ))% fewer tokens"; fi
  } | tee "$RUN/bench.txt"
}

# Nothing is ever sent by warmd. This prints a prefilled issue link, the user reads it and decides.
common_feedback() {
  local repo=Vyrenbusiness-source/warmd body
  body="warmd $WARMD_VERSION, $OS, $KIND project

What got faster or better, or what broke:

$(cat "$RUN/bench.txt" 2>/dev/null)"
  echo "This text goes into the issue, nothing is sent until you submit it:"
  echo "$body" | cut -c1-100
  echo
  echo "https://github.com/$repo/issues/new?title=Feedback&body=$(printf '%s' "$body" | sed 's/%/%25/g; s/ /%20/g; s/,/%2C/g; s/#/%23/g; s/&/%26/g' | awk 'BEGIN{ORS="%0A"}{print}')"
}

# Outline with line numbers. Agents read the range they need, not a 2000-line file.
code_map() {
  [ -n "${1:-}" ] || { echo "warmd map <file or name>"; return 2; }
  local files
  if [ -f "$1" ]; then files="$1"
  else files="$(find "$PROJECT" -type f \( -name "$1" -o -name "$1.*" \) -not -name '*.meta' -not -path '*/node_modules/*' -not -path '*/.git/*' -not -path '*/Library/*' -not -path '*/.godot/*' -not -path '*/dist/*' -not -path '*/build/*' | sort | head -8)"; fi
  [ -n "$files" ] || { echo "warmd map: nothing named $1"; return 1; }
  printf '%s\n' "$files" | while IFS= read -r f; do
    echo "== ${f##*/}"
    case "$f" in
      *.cs) grep -nE '^ {0,8}(\[[^]]*\] *)?((public|private|protected|internal|static|override|sealed|partial|abstract|async|virtual|unsafe|readonly) +)*(class|struct|enum|interface) |^ {4,8}(\[[^]]*\] *)?((public|private|protected|internal|static|override|sealed|abstract|async|virtual|unsafe) +)*[A-Za-z_][][A-Za-z_0-9<>,.]* +[A-Za-z_][A-Za-z_0-9]*(<[^>]*>)? *\(' "$f" | grep -vE ':\s*(return|new|await|throw|else|if|for|foreach|while|switch|using|var) ';;
      *.gd) grep -nE '^(class_name|class|extends|signal|enum|const|@export|static func|func) ' "$f";;
      *.ts|*.tsx|*.js|*.jsx|*.mjs|*.vue|*.svelte) grep -nE '^(export +)?(default +)?(async +)?(function|class|const|interface|type|enum) ' "$f";;
      *.py) grep -nE '^\s*(async +)?(def|class) ' "$f";;
      *.rs) grep -nE '^\s*(pub(\([a-z]+\))? +)?(async +)?(fn|struct|enum|trait|impl|mod) ' "$f";;
      *.go) grep -nE '^(func|type) ' "$f";;
      *.css|*.scss) grep -nE '^[^ @}/*][^{]*\{|^@(media|layer|container)' "$f";;
      *.html) grep -nE '<(section|header|footer|main|nav|article|h1|h2|form)\b' "$f";;
      *) grep -nE '^[A-Za-z#]' "$f";;
    esac | sed -E 's/^([0-9]+):[[:space:]]*/\1 /' | cut -c1-110
  done | head -60
}

# Only on request: a silent self-update would run new code on every machine and break the promise that warmd sends and fetches nothing by itself.
common_update() {
  [ -d "$WARMD_HOME/.git" ] || { echo "FAIL not a git install, run install.sh again"; return 2; }
  local before; before="$(git -C "$WARMD_HOME" rev-parse --short HEAD)"
  git -C "$WARMD_HOME" pull -q --ff-only || { echo "FAIL could not update, local changes in $(native_path "$WARMD_HOME")?"; return 1; }
  local after; after="$(git -C "$WARMD_HOME" rev-parse --short HEAD)"
  if [ "$before" = "$after" ]; then echo "OK already current ($after)"; else echo "OK updated $before to $after"; fi
}

common_status() {
  if [ "$KIND" = none ]; then echo "warmd $WARMD_VERSION: no known project type at $(native_path "$PROJECT")"; else echo "warmd $WARMD_VERSION: $KIND project at $(native_path "$PROJECT")"; fi
  local held=("$CACHE_ROOT"/slots/*); [ -e "${held[0]}" ] || held=()
  echo "heavy runs: ${#held[@]} of $(slots_max)"
  [ -n "$(type -t team_agents)" ] || . "$WARMD_HOME/lib/team.sh" 2>/dev/null
  [ -n "$(type -t team_agents)" ] && echo "parallel agents: up to $(team_agents)${CFG_agents:+ (warmd.conf)}"
  # Places and the backlog (lib/backlog.sh): a free place with startable work is said with the command that fills it
  if [ -n "$GIT_ROOT" ] && [ "$(type -t bl_scan)" = function ]; then
    bl_scan; echo "agent places: $BL_RUN of $BL_CAP used, $BL_FREE free; backlog: ${#BL_READY[@]} startable of $BL_N$([ "$BL_PROP" -gt 0 ] && echo ", $BL_PROP proposed")"
    backlog_nudge || true
  fi
  local m avail total; if m="$(tune_mem)"; then read -r avail total <<< "$m"; echo "RAM free: $(( avail / 1048576 )) MB of $(( total / 1048576 )) MB ($(( avail * 100 / total ))%)"; fi
  # Every Unity editor on the machine with its project: an editor someone else started blocks this project's daemon
  local pid path flags what n=0 mine=0 me; me="$(native_path "$PROJECT")"; me="${me%/}"
  while IFS='	' read -r pid path flags; do
    [ -n "$pid" ] || continue; n=$((n+1))
    case "$flags" in *d*) what="warmd daemon";; *b*) what=batchmode;; *) what=window;; esac
    echo "Unity pid $pid: $path ($what)$([ "${path,,}" = "${me,,}" ] && echo ", this project")"
    [ "${path,,}" = "${me,,}" ] && mine=1
  done < <([ "$KIND" = unity ] || [ "${WARMD_STATUS_UNITY:-0}" = 1 ] && unity_procs)
  # The editor writes Library/EditorInstance.json while it has the project open: it counts even when its command line
  # names the project in a form the process list does not show
  if [ "$KIND" = unity ] && [ $mine = 0 ] && unity_instance_pid "$PROJECT"; then
    echo "Unity pid $REPLY: $me (window, Library/EditorInstance.json), this project"; n=$((n+1))
  fi
  [ "$KIND" = unity ] && [ $n = 0 ] && echo "Unity editors: none running"
  # The running batch: per branch its last commit and how old it is
  local b wt line now; b="$([ -n "$GIT_ROOT" ] && git -C "$PROJECT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/warmd-batch"
  if [ -s "$b" ]; then
    now="$(date +%s)"
    while IFS= read -r wt; do
      wt="${wt%$'\r'}"; [ -n "$wt" ] || continue
      line="$(git -C "$wt" log -1 --format='%h %ct %s' 2>/dev/null)" || { echo "batch $wt: folder missing"; continue; }
      read -r sha ct subj <<< "$line"
      echo "batch $(git -C "$wt" branch --show-current 2>/dev/null): $sha $(( (now - ct) / 60 )) min ago, $(printf '%s' "$subj" | cut -c1-50)"
    done < "$b"
  fi
}

common_doctor() {
  echo "detected: $([ "$KIND" = none ] && echo "no known project type" || echo "$KIND") at $(native_path "$PROJECT")"
  local fix_git="install git with your package manager" fix_py="install python 3 with your package manager" bin="${WARMD_BIN:-$HOME/.local/bin}"
  [ "$OS" = win ] && { fix_git="winget install --id Git.Git -e"; fix_py="winget install --id Python.Python.3.12 -e"; }
  # printf %()T needs bash 4.2, macOS ships 3.2
  if [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" = 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then echo "ok bash $BASH_VERSION"
  else echo "MISSING bash 4.2 or newer, this is $BASH_VERSION. Fix: $([ "$OS" = win ] && echo "$fix_git" || echo "install a current bash")"; fi
  command -v git >/dev/null 2>&1 && echo "ok git" || echo "MISSING git (cache, check and agents need it). Fix: $fix_git"
  [ -n "$GIT_ROOT" ] && echo "ok git repo" || echo "note: not a git repo, cache and agent commands are off. Fix: git init"
  if command -v warmd >/dev/null 2>&1; then echo "ok warmd on PATH"
  else echo "MISSING warmd on PATH in this shell. Fix: echo 'export PATH=\"$bin:\$PATH\"' >> ~/.bashrc, then open a new terminal"; fi
  if [ "$OS" = win ]; then
    command -v powershell.exe >/dev/null 2>&1 && echo "ok powershell.exe" || echo "MISSING powershell.exe on PATH (process checks need it). Fix: add C:\\Windows\\System32\\WindowsPowerShell\\v1.0 to PATH"
    # Git Bash takes PATH from Windows, so a folder seen here is seen by PowerShell and cmd too
    if [ ! -f "$bin/warmd.cmd" ]; then echo "MISSING warmd.cmd, PowerShell and cmd cannot start warmd. Fix: run install.sh again in Git Bash"
    else case ":$PATH:" in *":$bin:"*) echo "ok warmd.cmd for PowerShell and cmd";;
      *) echo "MISSING $(native_path "$bin") on the Windows user PATH. Fix: run install.sh again, or in PowerShell: [Environment]::SetEnvironmentVariable('Path', \"\$([Environment]::GetEnvironmentVariable('Path','User'));$(cygpath -w "$bin" 2>/dev/null)\", 'User')";; esac; fi
  fi
  # The Store alias python.exe exists but runs nothing, so try a real import
  local p ok_py=""; for p in python3 python; do "$p" -c 'import json' >/dev/null 2>&1 && { ok_py="$p"; break; }; done
  [ -n "$ok_py" ] && echo "ok $ok_py (agent hooks)" || echo "MISSING python (only agent hooks need it, warmd init works without). Fix: $fix_py"
}

# What an agent pays for before it does anything. Tests are rarely the biggest cost, this shows the real one.
common_audit() {
  local root="${GIT_ROOT:-$PROJECT}" f size total=0
  echo "loaded on every turn (each line costs on all following turns):"
  for f in CLAUDE.md AGENTS.md .cursorrules; do
    [ -f "$root/$f" ] || continue
    size="$(wc -c < "$root/$f" | tr -d ' ')"; total=$((total + size))
    echo "  ~$((size / 4)) tokens  every turn  $f"
  done
  [ "$total" -gt 20000 ] && echo "  warning: over 5k tokens, move detail to files read on demand"
  echo "largest documents an agent may read:"
  { git -C "$root" ls-files '*.md' '*.txt' 2>/dev/null || find "$root" -name '*.md' -not -path '*/node_modules/*'; } | tr -d '\r' | while IFS= read -r f; do
    [ -f "$root/$f" ] && echo "$(wc -c < "$root/$f" | tr -d ' ') $f"
  done | sort -rn | head -6 | awk '{printf "  ~%d tokens  %s\n", $1/4, $2}'
  echo "images: about width x height / 750 tokens. warmd shot costs ~520 (desktop) and ~560 (phone), a full 1440x900 shot ~1730."
}

# Instructions for any agent: short, because this text is loaded on every turn. Claude Code reads agents and CLAUDE.md from the repo root.
common_init() {
  local f done=0 root="${GIT_ROOT:-$PROJECT}"
  mkdir -p "$root/.claude/agents"
  cp "$WARMD_HOME"/agents/warmd-*.md "$root/.claude/agents/"
  for f in CLAUDE.md AGENTS.md; do
    [ -f "$root/$f" ] || continue
    instr_sync "$root/$f"; done=1
  done
  [ $done = 1 ] || instr_sync "$root/AGENTS.md"
  echo "OK agent definitions in .claude/agents, instructions in CLAUDE.md or AGENTS.md"
  init_union_hint "$root"
  # A session started in another folder never sees these agents (lib/team.sh session_dir_r)
  if [ "$(type -t session_dir_r)" = function ]; then
    session_dir_r; local a b; a="$(native_path "${REPLY:-?}")"; b="$(native_path "$root")"
    [ "${a,,}" = "${b,,}" ] || echo "WARN this Claude Code session started in ${REPLY:+$(native_path "$REPLY")}${REPLY:-another folder}, its Agent tool does not see $(native_path "$root")/.claude/agents. Start Claude Code in $(native_path "$root"); until then warmd split prints FALLBACK lines for general-purpose agents"
  fi
}

# Docs every branch adds to (a changelog, a progress list) conflicted in nearly every merge of parallel agents. init names
# the Markdown files most of the last 200 commits touched that have no merge driver yet, and the .gitattributes line that
# keeps the lines of both sides (merge=union). Only said, never written: union suits files whose lines are only added.
init_union_hint() { # root
  local n f l=()
  git -C "$1" rev-parse -q --verify HEAD >/dev/null 2>&1 || return 0
  while read -r n f; do
    [ "$n" -ge "${WARMD_UNION_MIN:-5}" ] 2>/dev/null || continue
    [[ $(git -C "$1" check-attr merge -- "$f" 2>/dev/null) == *": merge: unspecified" ]] || continue
    l+=("$f")
  done < <(git -C "$1" log -200 --format= --name-only -- '*.md' 2>/dev/null | tr -d '\r' | grep -v '^$' | sort | uniq -c | sort -rn | head -5)
  [ ${#l[@]} -gt 0 ] || return 0
  echo "NOTE Markdown files most commits edit, parallel branches conflict there: ${l[*]}. For a file whose lines are only added (changelog, progress list), this line in .gitattributes keeps both sides at a merge:"
  for f in "${l[@]}"; do echo "  $f merge=union"; done
}

# The warmd block in CLAUDE.md or AGENTS.md stays current: between its markers it is replaced when warmd brings a newer one
# (warmd init, and the session start hook in the shared checkout). A file without markers gets the block appended, an older
# unmarked block (a "## warmd" section that starts with "Use `warmd` for every build") is replaced in place.
INSTR_START='<!-- warmd: kept current by warmd, edits between these lines are replaced -->'
INSTR_END='<!-- /warmd -->'
instr_sync() { # file -> 0 when it changed, 1 when it was current
  local f="$1" blk="$WARMD_HOME/agents/INSTRUCTIONS.md" mode=append
  [ -f "$blk" ] || return 1
  if [ -f "$f" ]; then
    if grep -qxF "$INSTR_START" "$f"; then mode=marked
    elif grep -qx '## warmd' "$f" && grep -qF 'Use `warmd` for every build' "$f"; then mode=legacy; fi
  fi
  awk -v s="$INSTR_START" -v e="$INSTR_END" -v bf="$blk" -v mode="$mode" '
    BEGIN { while ((getline l < bf) > 0) b = b l "\n"; blk = s "\n" b e }
    mode == "marked" && $0 == s { skip = 1; print blk; next }
    mode == "marked" && skip { if ($0 == e) skip = 0; next }
    mode == "legacy" && !done && $0 == "## warmd" { skip = 1; done = 1; print blk; next }
    mode == "legacy" && skip { if ($0 ~ /^## / || $0 ~ /^# /) { skip = 0; print ""; print } ; next }
    { print }
    END { if (mode == "append") { if (NR > 0) print ""; print blk } }' "$f" 2>/dev/null > "$f.warmd" < /dev/null
  if [ -f "$f" ] && cmp -s "$f" "$f.warmd"; then rm -f "$f.warmd"; return 1; fi
  mv -f "$f.warmd" "$f"
}
