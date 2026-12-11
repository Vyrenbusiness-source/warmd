# warmd backlog: follow-up tasks of a project, waiting for a free agent place. Same line as a warmd split task file
# (name | goal | done check | files | tier=...), plus an optional after=<task>[,<task>] field: the entry starts only
# once those tasks are done (finished and merged into the base). Open points of finished agents (warmd finish --open,
# an "Open:" section in their report or last message) land in a proposals file the lead takes with one command.
# Both files live in the base checkout's .warmd: every worktree of the project reads and writes the same ones.
# A place left empty while startable work waited cost a batch 4 of 6 places for 20 minutes: split, finish, merge, watch,
# status and the hooks say "FREE <n> of <cap> agent places" with the command that fills them (backlog_nudge).
reg backlog "warmd backlog [list | add <line> | add -f <file> | drop <name>... | accept <name>...|all [--files a,b] [--check <text>] | start [name...]]  follow-up tasks; start splits the startable ones into the free agent places" backlog_main

# The base checkout's .warmd, asked once per process: warmd watch looks every round
bl_dir_r() { [ -n "${BL_DIR:-}" ] || BL_DIR="$(dirname "$(ledger_taskdir)")"; REPLY="$BL_DIR"; }
bl_file_r() { bl_dir_r; REPLY="$REPLY/backlog.txt"; }
bl_prop_r() { bl_dir_r; REPLY="$REPLY/backlog-proposed.txt"; }
bl_common_r() { REPLY="$(git -C "$GIT_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; }

# bl_fields <line>: name goal check files ftier fafter ffrom of one backlog line (task_fields, trimmed), 1 for a blank or # line
bl_fields() {
  task_fields "$1"
  name="$(trim "$name")"; goal="$(trim "$goal")"; check="$(trim "$check")"; files="$(files_norm "$files")"
  case "$name" in \#*|"") return 1;; esac
  return 0
}
# bl_line: the backlog line of the parsed fields; --split drops after= and from=, split needs neither
bl_line() {
  local l="$name | $goal | $check | ${files:-none}"
  [ -n "$ftier" ] && l="$l | tier=$ftier"
  [ "${1:-}" = --split ] && { printf '%s\n' "$l"; return; }
  [ -n "$fafter" ] && l="$l | after=$fafter"
  [ -n "$ffrom" ] && l="$l | from=$ffrom"
  printf '%s\n' "$l"
}
bl_names() { # file -> the names of its entries, one per line
  local line name goal check files ftier fafter ffrom
  [ -f "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do bl_fields "${line%$'\r'}" && printf '%s\n' "$name"; done < "$1"
}
bl_has() { # name -> 0 when the backlog or the proposals hold it
  local f; bl_file_r; f="$REPLY"; bl_names "$f" | grep -qxF "$1" && return 0
  bl_prop_r; bl_names "$REPLY" | grep -qxF "$1"
}
bl_remove() { # file name -> 0 when it held the entry
  local f="$1" line keep="" hit=1 name goal check files ftier fafter ffrom
  [ -f "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    if bl_fields "$line" && [ "$name" = "$2" ]; then hit=0; continue; fi
    keep="$keep$line"$'\n'
  done < "$f"
  printf '%s' "$keep" > "$f"
  return $hit
}

# A dependency is done when its work is in the base: warmd finish marked it done and its branch is merged into the base
# or gone, or its branch was merged with a merge commit of its own (merged by hand, no finish). An entry still in the
# backlog or the proposals is not done; neither is a task warmd never heard of.
bl_dep_done() { # name
  local d="$1" common tip base
  bl_has "$d" && return 1
  bl_common_r; common="$REPLY"; base="$(base_branch)"
  tip="$(git -C "$GIT_ROOT" rev-parse -q --verify "refs/heads/warmd/$d" 2>/dev/null)"
  if [ -z "$tip" ]; then [ -f "$common/warmd-auto/done/$d" ]; return; fi
  git -C "$GIT_ROOT" merge-base --is-ancestor "$tip" "$base" 2>/dev/null || return 1
  [ -f "$common/warmd-auto/done/$d" ] && return 0
  ! git -C "$GIT_ROOT" rev-list --first-parent "$base" 2>/dev/null | grep -qxF "$tip"
}
# bl_deps_done <a,b>: 0 when all are done, else REPLY names the first that is not
bl_deps_done() {
  local d; for d in ${1//,/ }; do bl_dep_done "$d" || { REPLY="$d"; return 1; }; done
  return 0
}
# Two file lists overlap when one path equals or contains the other (a folder holds its files)
bl_overlap() { # path path
  local a="${1%/}" b="${2%/}"
  [ "$a" = "$b" ] || [[ $b == "$a"/* ]] || [[ $a == "$b"/* ]]
}

# bl_scan: places and backlog state.
#   BL_CAP agent places (agents= or the machine), BL_RUN running tasks of the batch, BL_FREE free places
#   BL_READY startable entries in file order (dependencies done, no file of a running task or of an earlier startable
#   entry), BL_WHY[name] why another one waits, BL_LINE[name] its line, BL_N entries, BL_PROP proposals
bl_scan() {
  local f line name goal check files ftier fafter ffrom common batch owned taken=" " o x fl why
  BL_READY=(); BL_N=0; BL_PROP=0; declare -gA BL_WHY=() BL_LINE=()
  bl_common_r; common="$REPLY"; batch="$common/warmd-batch"
  team_running_r "$batch"; BL_RUN="$REPLY"; local live=" ${TEAM_RUN_NAMES:-} "
  if [ -n "${BL_GONE:-}" ] && [[ $live == *" $BL_GONE "* ]]; then live="${live/ $BL_GONE / }"; BL_RUN=$((BL_RUN - 1)); fi
  BL_CAP="$(team_agents)"; BL_FREE=$(( BL_CAP - BL_RUN )); [ "$BL_FREE" -lt 0 ] && BL_FREE=0
  owned=""; [ -f "$batch" ] && owned="$(shared_owned)"
  bl_prop_r; [ -f "$REPLY" ] && BL_PROP="$(bl_names "$REPLY" | grep -c .)"
  bl_file_r; f="$REPLY"; [ -f "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    bl_fields "${line%$'\r'}" || continue
    BL_N=$((BL_N + 1)); BL_LINE[$name]="$(bl_line)"; why=""
    case "$live" in *" $name "*) BL_WHY[$name]="runs already"; continue;; esac
    if [ -n "$fafter" ] && ! bl_deps_done "$fafter"; then BL_WHY[$name]="after $REPLY, not done yet"; continue; fi
    if [ -n "$files" ] && [ "$files" != none ]; then
      for fl in ${files//,/ }; do
        for o in $owned $taken; do
          x="${o%@*}"; bl_overlap "$fl" "$x" && { why="$fl overlaps $x of ${o##*@}"; break 2; }
        done
      done
    fi
    [ -n "$why" ] && { BL_WHY[$name]="$why"; continue; }
    BL_READY+=("$name")
    [ -n "$files" ] && [ "$files" != none ] && for fl in ${files//,/ }; do taken="$taken$fl@$name "; done
  done < "$f"
}

# backlog_nudge [--said | --new | --queue]: the FREE line when places are free and startable entries or proposals wait.
# Plain: print it (finish: a worker's output, the lead may never read it). --said: print it and remember it as said to
# the lead (split, merge, backlog). --new: print it only when it differs from the last one said (watch, the hooks: once
# per change). --queue: the same into the queue warmd watch drains (the stop job of an agent runs detached, nobody
# reads its output). BL_GONE=<task>: that task's agent just ended, its place counts as free. 1: nothing said.
backlog_nudge() {
  local mode="${1:-}" common st sig n p take i list="" msg
  [ "${BL_NO_NUDGE:-0}" = 1 ] && return 1   # first: the stop job of every agent passes here, no git for nothing
  [ -n "$GIT_ROOT" ] || return 1
  bl_common_r; common="$REPLY"; st="$common/warmd-auto/nudge"
  bl_file_r; local bf="$REPLY"; bl_prop_r
  { [ -s "$bf" ] || [ -s "$REPLY" ]; } || { rm -f "$st"; return 1; }
  bl_scan
  n=${#BL_READY[@]}; p="$BL_PROP"
  if [ "$BL_FREE" -le 0 ] || { [ "$n" = 0 ] && [ "$p" = 0 ]; }; then rm -f "$st"; return 1; fi
  take=$n; [ "$take" -gt "$BL_FREE" ] && take=$BL_FREE
  for (( i = 0; i < take; i++ )); do list="$list${list:+, }${BL_READY[$i]}"; done
  [ "$n" -gt "$take" ] && list="$list (+$((n - take)) more for the next free place)"
  msg=""
  if [ "$n" -gt 0 ]; then
    msg="FREE $BL_FREE of $BL_CAP agent places, $n backlog task$([ "$n" = 1 ] || echo s) can start now: $list. Lead: run warmd backlog start now and start its AGENT lines, before any merge, build, bake or CI wait"
  fi
  if [ "$p" -gt 0 ]; then
    [ -n "$msg" ] && msg="$msg"$'\n'
    msg="${msg}PROPOSED $p open point$([ "$p" = 1 ] || echo s) of finished agents wait$([ "$n" = 0 ] && echo " and $BL_FREE of $BL_CAP agent places are free"): warmd backlog list, take them with warmd backlog accept all (or <name>), then warmd backlog start"
  fi
  sig="$BL_FREE|${BL_READY[*]:0:$take}|$p"
  if [ "$mode" = --new ] || [ "$mode" = --queue ]; then
    local old=""; { IFS= read -r old < "$st"; } 2>/dev/null
    [ "$old" = "$sig" ] && return 1
  fi
  [ -n "$mode" ] && mkdir -p "${st%/*}" && printf '%s\n' "$sig" > "$st"
  if [ "$mode" = --queue ]; then auto_queue "$common" "${msg%%$'\n'*}"; else printf '%s\n' "$msg"; fi
  return 0
}

# bl_open_parse <file> [--last]: the open points of a report, one per line. An "Open" heading (Open, Open points,
# Offen, Offene Punkte, Follow-ups, Todo; Markdown # or ** or a colon) starts the list, a blank line after it or the next
# heading ends it; every bullet or numbered line in it is one point. "Open: <text>" on one line is one point.
# "none", "keine", "-" are none. --last reads only the last "## Last message" section (the stop hook's handoff note).
# bl_open_into <file> [last]: the same points appended to BL_PTS, awk only when the file names an open section
bl_open_into() {
  local x="" l; { IFS= read -r -d '' x < "$1"; } 2>/dev/null; x="${x,,}"
  [[ $x == *open* || $x == *offen* || $x == *follow* || $x == *todo* || $x == *next* ]] || return 0
  while IFS= read -r l; do [ -n "$l" ] && BL_PTS+=("$l"); done < <(bl_open_parse "$1" "${2:-}")
}
bl_open_parse() {
  [ -f "$1" ] || return 0
  awk -v last="${2:-}" '
    function norm(s) { gsub(/\r/, "", s); sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function head(s,   t) { t = tolower(s); gsub(/[#*_]/, "", t); t = norm(t); sub(/:$/, "", t); t = norm(t)
      return (t ~ /^(open|open points|open items|offen|offene punkte|follow-ups?|followups?|todo|to do|next)$/) }
    function none(s,   t) { t = tolower(norm(s)); gsub(/[.*_]/, "", t); return (t == "" || t == "none" || t == "keine" || t == "-" || t == "nothing" || t == "nichts") }
    { L[++n] = $0 }
    END {
      s = 1
      if (last != "") for (i = 1; i <= n; i++) if (L[i] ~ /^## Last message of the agent/) s = i + 1
      on = 0
      for (i = s; i <= n; i++) {
        l = L[i]; gsub(/\r/, "", l); t = norm(l)
        if (head(t)) { on = 1; got = 0; continue }
        if (!on && match(tolower(t), /^[#*_ ]*(open|open points|offen|offene punkte)[*_ ]*:[*_ ]*/)) {
          r = norm(substr(t, RLENGTH + 1)); if (!none(r)) print substr(r, 1, 200); continue
        }
        if (!on) continue
        if (t == "") { if (got) on = 0; continue }
        if (t ~ /^#/ || t ~ /^\*\*[^*]+\*\*:?$/) { on = 0; continue }
        if (match(t, /^([-*+]|[0-9]+[.)])[ \t]+/)) { r = norm(substr(t, RLENGTH + 1)); got = 1; if (!none(r)) print substr(r, 1, 200); continue }
        if (got) on = 0
      }
    }' "$1"
}

# backlog_propose <task> <point>...: open points of a finished task go to the proposals, one entry each, named
# <task>-o<n>, owning the task's files. A point already in the backlog or the proposals is not added twice.
backlog_propose() {
  local task="$1" td files pf bf pt n=0 added="" k name goal check ftier fafter ffrom line; shift
  [ $# -gt 0 ] || return 0
  td="$(ledger_taskdir)"; files="$(sed -n 's/^Files you own: //p' "$td/$task.md" 2>/dev/null | head -1)"
  case "$files" in ""|none*) files=none;; esac
  bl_prop_r; pf="$REPLY"; bl_file_r; bf="$REPLY"; mkdir -p "${pf%/*}"
  for pt in "$@"; do
    pt="$(trim "$pt")"; [ -n "$pt" ] || continue
    # A whole task line (name | goal | check | files) is taken as it is
    if [[ $pt == *"|"*"|"*"|"* ]] && bl_fields "$pt" && [ -n "$check" ] && [ -n "$files" ]; then ffrom="$task"; line="$(bl_line)"
    else
      pt="${pt//|//}"
      grep -qF -- "| $pt |" "$bf" "$pf" 2>/dev/null && continue
      k=1; while bl_has "$task-o$k" || case " $added " in *" $task-o$k "*) true;; *) false;; esac; do k=$((k + 1)); done
      name="$task-o$k"; goal="$pt"; check="the open point is solved, warmd check is green"; ftier=""; fafter=""; ffrom="$task"
      [ "$files" = none ] && files=""
      line="$(bl_line)"
    fi
    bl_has "${line%% |*}" && continue
    printf '%s\n' "$line" >> "$pf"; added="$added ${line%% |*}"; n=$((n + 1))
  done
  [ $n -gt 0 ] && echo "OPEN $n point$([ $n = 1 ] || echo s) of $task saved as backlog proposals:$added. Lead: warmd backlog accept all (or <name>), then warmd backlog start"
  return 0
}
# backlog_report_points <taskfile> <worktree>: into BL_PTS the open points of the task's own report: a .md file its
# Goal or Done when line names (relative to the worktree, or absolute) with an Open section
backlog_report_points() {
  local tf="$1" wt="$2" w p l seen=" "
  [ -f "$tf" ] || return 0
  # Builtins only: the stop job of every agent runs this
  while IFS= read -r l || [ -n "$l" ]; do
    case "$l" in "Goal: "*|"Done when: "*) ;; *) continue;; esac
    [[ $l == *.md* ]] || continue
    for w in ${l//[,;()\"\`\']/ }; do
      w="${w%.}"; [[ $w == *.md ]] || continue
      p="$w"; [ -f "$p" ] || p="$wt/$w"; [ -f "$p" ] || continue
      case "$seen" in *" $p "*) continue;; esac; seen="$seen$p "
      bl_open_into "$p"
    done
  done < "$tf"
}

backlog_main() {
  detect_project; need_git
  local sub="${1:-list}"; [ $# -gt 0 ] && shift
  case "$sub" in
    list) backlog_list;;
    add) backlog_add "$@";;
    drop) backlog_drop "$@";;
    accept) backlog_accept "$@";;
    start) backlog_start "$@";;
    nudge) backlog_nudge "$@" || true;;
    *) echo "warmd backlog [list | add <line> | add -f <file> | drop <name>... | accept <name>...|all | start [name...]]"; return 2;;
  esac
}

backlog_list() {
  local n pf line name goal check files ftier fafter ffrom r
  bl_scan
  bl_file_r
  if [ "$BL_N" = 0 ]; then echo "backlog empty ($(native_path "$REPLY"))"
  else
    while IFS= read -r line || [ -n "$line" ]; do
      bl_fields "${line%$'\r'}" || continue
      r=0; for n in "${BL_READY[@]}"; do [ "$n" = "$name" ] && r=1; done
      if [ $r = 1 ]; then echo "READY $name: ${goal:0:90} [${files:-none}]"; else echo "WAIT $name: ${BL_WHY[$name]:-}"; fi
    done < "$REPLY"
  fi
  bl_prop_r; pf="$REPLY"
  if [ -s "$pf" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      bl_fields "${line%$'\r'}" || continue
      echo "PROPOSED $name: ${goal:0:110}${ffrom:+ (open point of $ffrom)} [${files:-none}]"
    done < "$pf"
  fi
  echo "places: $BL_RUN of $BL_CAP used, $BL_FREE free; backlog: ${#BL_READY[@]} startable of $BL_N$([ "$BL_PROP" -gt 0 ] && echo ", $BL_PROP proposed")"
  backlog_nudge --said || true
}

backlog_add() {
  local src="" lines line name goal check files ftier fafter ffrom bf n=0 bad=0 seen=" "
  if [ "${1:-}" = -f ]; then src="${2:-}"; [ -f "$src" ] || { echo "FAIL warmd backlog add -f <file>: no file ${src:-given}"; return 2; }; lines="$(tr -d '\r' < "$src")"
  else lines="$*"; fi
  [ -n "${lines//[[:space:]]/}" ] || { echo "warmd backlog add \"name | goal | done check | files [| tier=mid] [| after=<task>]\""; return 2; }
  bl_file_r; bf="$REPLY"; mkdir -p "${bf%/*}"
  # Every line is checked first: a bad one adds nothing
  while IFS= read -r line; do
    bl_fields "$line" || continue
    [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || { echo "GAP $name: a name is letters, digits, . _ -"; bad=1; }
    [ -n "$goal" ] || { echo "GAP $name: no goal"; bad=1; }
    [ -n "$check" ] || { echo "GAP $name: no done check"; bad=1; }
    [ -n "$files" ] || { echo "GAP $name: no files (write none for a read-only task)"; bad=1; }
    bl_has "$name" && { echo "GAP $name: already in the backlog or the proposals"; bad=1; }
    case "$seen" in *" $name "*) echo "GAP $name: twice in this input"; bad=1;; esac; seen="$seen$name "
  done <<< "$lines"
  [ $bad = 0 ] || { echo "FAIL fix the gaps, nothing was added"; return 1; }
  while IFS= read -r line; do
    bl_fields "$line" || continue
    bl_line >> "$bf"; n=$((n + 1))
  done <<< "$lines"
  bl_scan
  echo "OK backlog: $n added, ${#BL_READY[@]} of $BL_N startable, $BL_FREE of $BL_CAP agent places free"
  backlog_nudge --said || true
}

backlog_drop() {
  [ $# -gt 0 ] || { echo "warmd backlog drop <name>..."; return 2; }
  local nm bf pf rc=0
  bl_file_r; bf="$REPLY"; bl_prop_r; pf="$REPLY"
  for nm in "$@"; do
    if bl_remove "$bf" "$nm" || bl_remove "$pf" "$nm"; then echo "OK $nm dropped from the backlog"
    else echo "FAIL $nm is not in the backlog or the proposals"; rc=1; fi
  done
  return $rc
}

# accept <name>...|all [--files a,b] [--check <text>]: proposals move into the backlog, with other files or done check
backlog_accept() {
  local want=() nf="" nc="" pf bf line keep="" name goal check files ftier fafter ffrom n=0 w hit
  while [ $# -gt 0 ]; do
    case "$1" in
      --files) nf="$(files_norm "${2:-}")"; shift;; --check) nc="${2:-}"; shift;;
      *) want+=("$1");;
    esac; shift
  done
  [ ${#want[@]} -gt 0 ] || { echo "warmd backlog accept <name>...|all [--files a,b] [--check <text>]"; return 2; }
  bl_prop_r; pf="$REPLY"; bl_file_r; bf="$REPLY"
  [ -s "$pf" ] || { echo "OK no proposals"; return 0; }
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"; hit=0
    if bl_fields "$line"; then for w in "${want[@]}"; do { [ "$w" = all ] || [ "$w" = "$name" ]; } && hit=1; done; fi
    if [ $hit = 1 ]; then
      [ -n "$nf" ] && files="$nf"; [ -n "$nc" ] && check="$nc"; ffrom=""
      bl_line >> "$bf"; n=$((n + 1))
    else keep="$keep$line"$'\n'; fi
  done < "$pf"
  printf '%s' "$keep" > "$pf"
  [ $n -gt 0 ] || { echo "FAIL no proposal named ${want[*]}: warmd backlog list"; return 1; }
  bl_scan
  echo "OK backlog: $n accepted, ${#BL_READY[@]} of $BL_N startable, $BL_FREE of $BL_CAP agent places free"
  backlog_nudge --said || true
}

# start [name...]: the startable entries (or the named ones) go through warmd split into the free places, at most as
# many as are free. An entry split leaves the backlog; one split refused (WAIT, FAIL) stays.
backlog_start() {
  local pick=() n w r tmp rc out bf left=0
  bl_scan
  if [ $# -gt 0 ]; then
    for w in "$@"; do
      r=0; for n in "${BL_READY[@]}"; do [ "$n" = "$w" ] && r=1; done
      if [ $r = 1 ]; then pick+=("$w")
      elif [ -n "${BL_LINE[$w]+x}" ]; then echo "WAIT $w: ${BL_WHY[$w]:-not startable}"
      else echo "FAIL $w is not in the backlog"; fi
    done
  else pick=("${BL_READY[@]}"); fi
  [ ${#pick[@]} -gt 0 ] || { echo "OK nothing to start: ${#BL_READY[@]} of $BL_N startable, $BL_FREE of $BL_CAP agent places free"; return 0; }
  if [ "$BL_FREE" -le 0 ]; then echo "WAIT all $BL_CAP agent places are taken (agents= in warmd.conf): ${pick[*]} stay in the backlog"; return 0; fi
  if [ ${#pick[@]} -gt "$BL_FREE" ]; then echo "WAIT ${pick[*]:$BL_FREE}: no free place, they stay in the backlog"; pick=("${pick[@]:0:$BL_FREE}"); fi
  tmp="$STATE/backlog-start.txt"; mkdir -p "$STATE"; : > "$tmp"
  for w in "${pick[@]}"; do
    local name goal check files ftier fafter ffrom
    bl_fields "${BL_LINE[$w]}" && bl_line --split >> "$tmp"
  done
  BL_NO_NUDGE=1 team_split "$tmp"; rc=$?
  rm -f "$tmp"
  bl_file_r; bf="$REPLY"
  for w in "${pick[@]}"; do
    case $'\n'"${SPLIT_SUM:-}" in *$'\n'"OK $w: "*) bl_remove "$bf" "$w" >/dev/null;; *) left=$((left + 1));; esac
  done
  [ $left = 0 ] || echo "WAIT $left of ${#pick[@]} stay in the backlog (the lines above say why)"
  backlog_nudge --said || true
  return $rc
}
