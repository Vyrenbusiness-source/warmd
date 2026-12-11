# Everything that differs between Windows (Git Bash), Linux and macOS lives here.
# $OSTYPE is set by bash itself, so no process starts
case "${OSTYPE:-$(uname -s)}" in
  msys*|cygwin*|mingw*|MINGW*|MSYS*|CYGWIN*) OS=win;;
  darwin*|Darwin) OS=mac;;
  *) OS=linux;;
esac

# Installed as a Claude Code plugin, warmd runs from the plugin cache and its agents are namespaced: warmd:warmd-worker.
# The plugin's hooks also pass --plugin (bin/warmd sets WARMD_PLUGIN=1 for them).
case "${WARMD_HOME:-}" in */plugins/cache/*) WARMD_PLUGIN=1;; esac
WARMD_PLUGIN="${WARMD_PLUGIN:-0}"; AGENT_NS=""; [ "$WARMD_PLUGIN" = 1 ] && AGENT_NS="warmd:"

# nap <seconds>: a wait without a process start. Under Git Bash every `sleep` is a new process, and some Windows machines
# keep kernel memory per process start until reboot: eight queued runs polling with sleep cost 64 starts a second and
# ate 40 GB in 40 minutes. read -t on a FIFO that nobody writes waits in bash itself. The FIFO is opened once per shell,
# subshells inherit the descriptor. Without mkfifo it falls back to sleep.
nap_init() {
  [ -n "${NAP_FD:-}" ] && return 0
  [ "${NAP_OFF:-0}" = 1 ] && return 1
  local f="${TMPDIR:-/tmp}/warmd-nap-$$-$RANDOM"
  mkfifo "$f" 2>/dev/null || { NAP_OFF=1; return 1; }
  exec {NAP_FD}<>"$f" || { NAP_OFF=1; rm -f "$f"; return 1; }
  rm -f "$f"
}
nap() {
  if nap_init; then read -r -t "$1" -u "$NAP_FD" _ 2>/dev/null; return 0; fi
  sleep "$1"
}

# On Windows /c/dir becomes C:/dir in pure bash, only other roots such as /tmp need cygpath
native_path() {
  if [ "$OS" != win ]; then printf '%s\n' "$1"; return; fi
  case "$1" in
    /[a-zA-Z]) _d="${1:1:1}"; printf '%s:/\n' "${_d^^}";;
    /[a-zA-Z]/*) _d="${1:1:1}"; printf '%s:%s\n' "${_d^^}" "${1:2}";;
    [a-zA-Z]:*) _d='\'; printf '%s\n' "${1//"$_d"//}";;
    *) cygpath -m "$1";;
  esac
}
# Shell pids work across every session on all systems and need no process listing, which stalls under load on Windows
shell_alive() { [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null; }
# .warmd/run/queued: this project's last run waited in a queue (slot, RAM, graphics, job lock). It goes when the wait ends
# or the next run starts. A run that died while queued leaves it: a wait is no failure of the agent (lib/auto.sh).
# queue_mark [reason] also sets the phase (lib/core.sh): a wait of 30 s prints "WAIT <reason>" once.
queue_mark() { [ -z "${PHASE_FILE:-}" ] || phase "WAIT ${1:-in a queue}"; [ -n "${RUN:-}" ] && [ -d "$RUN" ] && : > "$RUN/queued" 2>/dev/null; return 0; }
queue_done() { [ -z "${PHASE_FILE:-}" ] || phase "RUN ${CMD:-run}"; [ -n "${RUN:-}" ] && rm -f "$RUN/queued" 2>/dev/null; return 0; }

pid_alive() {
  [ -n "${1:-}" ] || return 1
  if [ "$OS" = win ]; then tasklist //FI "PID eq $1" //NH 2>/dev/null | grep -q " $1 "; else kill -0 "$1" 2>/dev/null; fi
}

# proc_snap: REPLY = a file, first line its time, then "pid<TAB>command line" of every process. Made once per warmd process
# and reused for WARMD_PROCS_TTL seconds (default 20): warmd watch asks for several worktrees and for gh watchers in one
# round, so one PowerShell start (several process objects on Windows) instead of two per worktree.
proc_snap() {
  local now t="" f="${TMPDIR:-/tmp}/warmd-procs-$$"
  printf -v now '%(%s)T' -1
  { read -r t < "$f"; } 2>/dev/null
  if ! [[ $t =~ ^[0-9]+$ ]] || [ $(( now - t )) -gt "${WARMD_PROCS_TTL:-20}" ]; then
    { echo "$now"
      if [ "$OS" = win ]; then
        powershell.exe -NoProfile -Command "Get-CimInstance Win32_Process | ForEach-Object { if (\$_.CommandLine) { [string]\$_.ProcessId + [char]9 + \$_.CommandLine.Replace([char]10, ' ') } }" 2>/dev/null | tr -d '\r'
      else ps -eo pid=,args= 2>/dev/null | sed 's/^ *\([0-9][0-9]*\) */\1	/'; fi
    } > "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f"
  fi
  REPLY="$f"
}
# procs_like <text> <must-not-match regex>: pids whose command line (backslashes read as /) holds <text>, any case, from
# proc_snap. A path is plain text here, no regex to escape.
procs_like() {
  local pid c t="${1,,}" ex="${2,,}" f; t="${t//\\//}"
  proc_snap; f="$REPLY"
  { read -r _; while IFS=$'\t' read -r pid c; do
      [ -n "$c" ] || continue; c="${c//\\//}"; c="${c,,}"
      [[ $c == *"$t"* ]] || continue
      [ -n "$ex" ] && [[ $c =~ $ex ]] && continue
      [[ $c == *get-ciminstance* ]] && continue
      echo "$pid"
    done; } < "$f" 2>/dev/null
}
# procs_cmdlines <regex>: command lines from proc_snap that match <regex>
procs_cmdlines() {
  local pid c f; proc_snap; f="$REPLY"
  { read -r _; while IFS=$'\t' read -r pid c; do [[ $c =~ $1 ]] && [[ $c != *Get-CimInstance* ]] && printf '%s\n' "$c"; done; } < "$f" 2>/dev/null
}
# procs <must-match regex> <must-not-match regex>: pids of processes by full command line
procs() {
  if [ "$OS" = win ]; then
    powershell.exe -NoProfile -Command "Get-CimInstance Win32_Process | Where-Object { \$c=\$_.CommandLine; \$c -and \$c.Replace('\\','/') -match '$1' -and \$c -notmatch '$2' -and \$c -notmatch 'Get-CimInstance' } | Select-Object -ExpandProperty ProcessId" 2>/dev/null | tr -d '\r'
  else
    ps -eo pid=,args= | grep -E -- "$1" | grep -vE -- "$2" | grep -v grep | awk '{print $1}'
  fi
}

kill_tree() {
  local pid="$1"
  if [ "$OS" = win ]; then taskkill //PID "$pid" //T //F >/dev/null 2>&1
  else pkill -9 -P "$pid" 2>/dev/null; kill -9 "$pid" 2>/dev/null; fi
}

# spawn <log> <program> <args...>: start detached, output goes to the log.
# SPAWN_STYLE=Normal shows the program's windows (default Hidden), SPAWN_PID=<file> receives the system pid.
spawn() {
  local log="$1" exe="$2"; shift 2
  if [ "$OS" = win ]; then
    local list="" a keep=""
    for a in "$@"; do list="$list'$(printf '%s' "$a" | sed "s/'/''/g")',"; done
    [ -n "${SPAWN_PID:-}" ] && keep="; Set-Content -Path '$(native_path "$SPAWN_PID")' -Value \$p.Id"
    powershell.exe -NoProfile -Command "\$p = Start-Process -PassThru -FilePath '$(native_path "$exe")' -ArgumentList ${list%,} -WindowStyle ${SPAWN_STYLE:-Hidden} -RedirectStandardOutput '$(native_path "$log")' -RedirectStandardError '$(native_path "$log.err")'$keep" >/dev/null 2>&1
  else
    nohup "$exe" "$@" > "$log" 2>&1 < /dev/null &
    [ -z "${SPAWN_PID:-}" ] || echo "$!" > "$SPAWN_PID"
  fi
}

find_browser() {
  local c
  for c in "${WARMD_BROWSER:-}" chrome google-chrome google-chrome-stable chromium chromium-browser msedge \
    "/c/Program Files/Google/Chrome/Application/chrome.exe" "/c/Program Files (x86)/Google/Chrome/Application/chrome.exe" \
    "/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe" "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"; do
    [ -n "$c" ] || continue
    if [ -x "$c" ]; then echo "$c"; return 0; fi
    if command -v "$c" >/dev/null 2>&1; then command -v "$c"; return 0; fi
  done
  return 1
}

cpu_count() {
  if [ "$OS" = win ] && [ -n "${NUMBER_OF_PROCESSORS:-}" ]; then echo "$NUMBER_OF_PROCESSORS"; return; fi
  getconf _NPROCESSORS_ONLN 2>/dev/null || echo "${NUMBER_OF_PROCESSORS:-4}"
}

# Unity editors by command line, AssetImportWorkers left out: one line per editor, pid<TAB>projectPath<TAB>flags
# (b = -batchmode, d = warmd's daemon). Pids are system pids; the path has forward slashes and no trailing slash.
unity_procs() {
  local pid c
  if [ "$OS" = win ]; then
    # shellcheck disable=SC2016  # PowerShell variables, not bash ones
    printf '%s\n' 'Get-CimInstance Win32_Process | ForEach-Object { $c = $_.CommandLine; if ($c -and $c -notmatch "AssetImportWorker|Get-CimInstance" -and $c -match "[^A-Za-z0-9]Unity(\.exe)?""?\s") { "{0}`t{1}" -f $_.ProcessId, $c } }' \
      | powershell.exe -NoProfile -NonInteractive -Command - 2>/dev/null | tr -d '\r'
  else
    ps -eo pid=,args= 2>/dev/null | grep -E '[/ ]Unity( |$)|Unity\.app' | grep -v -e AssetImportWorker -e grep | sed -E 's/^ *([0-9]+) +/\1\t/'
  fi | while IFS=$'\t' read -r pid c; do
    [[ $pid =~ ^[0-9]+$ ]] && unity_cmd_r "$c" && printf '%s\t%s\n' "$pid" "$REPLY"
  done; return 0
}
# unity_cmd_r <command line>: REPLY = projectPath<TAB>flags of a Unity editor's command line, 1 without a project path.
# The Hub starts the editor as "Unity.exe" "-projectPath" "D:\x y\Game": the flag itself in quotes, any case. A regex that
# wanted a space right after -projectPath saw no editor at all ("Unity editors: none running" with the editor open).
unity_cmd_r() {
  local c="$1" p f="" re='-projectpath"?[[:space:]]+("([^"]+)"|([^[:space:]"]+))' rb='(^|[[:space:]"])-batchmode([[:space:]"]|$)' nc=0
  shopt -q nocasematch && nc=1; shopt -s nocasematch
  [[ $c =~ $re ]] && p="${BASH_REMATCH[2]}${BASH_REMATCH[3]}" || p=""
  [ $nc = 1 ] || shopt -u nocasematch
  [ -n "$p" ] || return 1
  p="${p//\\//}"; p="${p%/}"
  [[ $c =~ $rb ]] && f=b
  [[ $c == *warmd-daemon* ]] && f="${f}d"
  REPLY="$p	$f"
}
# unity_instance_pid <project>: REPLY = the pid of the editor that has <project> open, from Library/EditorInstance.json,
# which Unity writes while the editor runs. 1 without that file or when the pid is no running Unity (a crashed editor's file).
unity_instance_pid() {
  local l p="" re='"process_id"[[:space:]]*:[[:space:]]*([0-9]+)'
  REPLY=""
  [ -f "$1/Library/EditorInstance.json" ] || return 1
  while IFS= read -r l || [ -n "$l" ]; do [[ $l =~ $re ]] && { p="${BASH_REMATCH[1]}"; break; }; done < "$1/Library/EditorInstance.json"
  [ -n "$p" ] || return 1
  if [ "$OS" = win ]; then tasklist //FI "PID eq $p" //NH 2>/dev/null | grep -qiE "^unity(\.exe)? +$p " || return 1
  else ps -p "$p" -o comm= 2>/dev/null | grep -qi unity || return 1; fi
  REPLY="$p"
}

# Ask a process to end, then end it hard. 0 when it is gone. Windows: taskkill without /F closes windows politely.
stop_gently() { # pid grace-seconds
  local i=0
  if [ "$OS" = win ]; then taskkill //PID "$1" >/dev/null 2>&1; else kill -TERM "$1" 2>/dev/null; fi
  while pid_alive "$1" && [ $i -lt "$2" ]; do nap 1; i=$((i+1)); done
  pid_alive "$1" || { STOP_HOW=friendly; return 0; }
  STOP_HOW=hard; kill_tree "$1"; i=0
  while pid_alive "$1" && [ $i -lt 8 ]; do nap 1; i=$((i+1)); done
  ! pid_alive "$1"
}
