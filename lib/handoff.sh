# Context handoff: a long-running agent pays for its whole history on every turn. Past 70% of the budget a fresh agent with a short note is cheaper.
# The note lives in the common git dir, so the worktree that writes it and the session that reads it see the same file.
handoff_dir() { echo "$(git -C "$PROJECT" rev-parse --path-format=absolute --git-common-dir)/warmd-handoff"; }

# Called from write_task: remembers where the task lives, a worktree has no copy of it
handoff_register() { # name taskfile tier
  mkdir -p "$(handoff_dir)"
  { echo "$2"; echo "$3"; } > "$(handoff_dir)/$1.task"
}

# handoff_reads <name>: the files the agent read, one per line, relative to the worktree where they are inside it.
# WARMD_HANDOFF_READS names a list the hook already made from the agent's transcript; else the newest transcript of a
# subagent that names this task (the agent that runs the handoff writes it right now) gives them.
handoff_reads() {
  local name="$1" list="${WARMD_HANDOFF_READS:-}" tp="" root="${WARMD_TRANSCRIPTS:-$HOME/.claude/projects}" tmp="" g n=0 f
  if [ -z "$list" ] && [ -d "$root" ]; then
    tp="$(find "$root" -path '*/subagents/*' -name '*.jsonl' -mmin -60 -exec grep -lF "tasks/$name.md" {} + 2>/dev/null | while IFS= read -r f; do printf '%s\t%s\n' "$(date -r "$f" +%s)" "$f"; done | sort -rn | head -1 | cut -f2)"
    if [ -n "$tp" ]; then
      declare -F hook_py_r >/dev/null || . "$WARMD_HOME/lib/hook.sh"
      if hook_py_r; then
        local py="$REPLY"; tmp="$(mktemp)"; auto_esc_r "$(native_path "$tp")"
        WARMD_READS="$tmp" "$py" -c "$HOOK_PY_TRANSCRIPT" <<< "{\"agent_transcript_path\":\"$REPLY\"}" >/dev/null 2>&1
        list="$tmp"
      fi
    fi
  fi
  [ -n "$list" ] && [ -s "$list" ] || { [ -n "$tmp" ] && rm -f "$tmp"; return 0; }
  g="$(native_path "$GIT_ROOT")"
  while IFS= read -r f; do
    f="${f%$'\r'}"; [ -n "$f" ] || continue
    case "${f,,}" in "${g,,}"/*) f="${f:${#g}+1}";; esac
    printf '%s\n' "$f"; n=$((n + 1)); [ $n -ge 40 ] && break
  done < "$list"
  [ -n "$tmp" ] && rm -f "$tmp"
  return 0
}

# warmd handoff <name> "<what is done>" "<what is next>" [--cmd "<exact next command>"] [--read "<file: finding; ...>"]
# The note carries what the next agent would otherwise read again: commits, changed files, the files read (from the
# transcript) with the findings given by --read, the last red run with its error lines, and the exact next command.
# The agent's own handoff right after the automatic one (the hook saved at the limit and asked for it) replaces that
# automatic section: one round, not two. Three rounds at most.
team_handoff() {
  need_git
  shared_guard   # the main checkout during a batch: the handoff belongs to the task's worktree
  local name="" done_text="" next_text="" cmd="" readtxt="" dir task tier note round model auto=0 last lastn pos=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --cmd) cmd="${2:-}"; shift;; --cmd=*) cmd="${1#*=}";;
      --read) readtxt="${2:-}"; shift;; --read=*) readtxt="${1#*=}";;
      *) pos=$((pos + 1)); case $pos in 1) name="$1";; 2) done_text="$1";; 3) next_text="$1";; esac;;
    esac; shift
  done
  [ -n "$name" ] && [ -n "$done_text" ] && [ -n "$next_text" ] || { echo "warmd handoff <name> \"what is done\" \"what is next\" [--cmd \"<next command>\"] [--read \"<file: finding; ...>\"]"; return 2; }
  dir="$(handoff_dir)"
  [ -f "$dir/$name.task" ] || { echo "FAIL unknown task $name"; return 2; }
  [ -n "$(git -C "$GIT_ROOT" status --porcelain -uno | grep -vE '\.sln[x]?$|^ M .*\.uid$')" ] && { echo "FAIL commit your work first, a handoff must not lose anything"; return 1; }
  task="$(sed -n 1p "$dir/$name.task")"; tier="$(sed -n 2p "$dir/$name.task")"
  note="$dir/$name.md"
  case "$done_text" in "Automatic handoff at "*) auto=1;; esac
  round=$(( $(grep -c '^## Handoff' "$note" 2>/dev/null || true) + 1 ))
  # The last section of the note: its round, and whether the hook wrote it (the agent's own handoff then takes its place)
  if [ "$round" -gt 1 ]; then
    lastn="$(grep -n '^## Handoff' "$note" | tail -1 | cut -d: -f1)"
    last="$(tail -n +"$lastn" "$note")"
    if [ $auto = 0 ] && printf '%s\n' "$last" | grep -q '^Done: Automatic handoff at '; then
      head -n $(( lastn - 1 )) "$note" > "$note.tmp" && mv -f "$note.tmp" "$note"; round=$(( round - 1 ))
    elif [ $auto = 1 ] && ! printf '%s\n' "$last" | grep -q '^Done: Automatic handoff at ' && [ "$(printf '%s\n' "$last" | head -1 | sed 's/.* at //')" = "$(git -C "$GIT_ROOT" rev-parse --short HEAD)" ]; then
      round=$(( round - 1 ))   # the agent handed off itself on this commit just before the limit: its note stands
      model="$(tier_model "$tier")"
      echo "AGENT $name: subagent_type=$(task_agent "$tier" "$task") model=$model prompt=\"Read $task, then $(native_path "$note"): it lists the files already read, the last red run and the next command; continue from there, open a listed file only to change it, do not redo finished work.$(agent_state "$GIT_ROOT")\""
      return 0
    fi
  fi
  [ "$round" -le 3 ] || { echo "FAIL $name was handed off 3 times, split it or ask a human"; return 1; }
  [ "${CFG_push:-}" = off ] || git -C "$GIT_ROOT" push -q -u origin HEAD 2>/dev/null
  local base; base="$(base_branch)"
  {
    echo "## Handoff $round, $(git -C "$GIT_ROOT" branch --show-current) at $(git -C "$GIT_ROOT" rev-parse --short HEAD)"
    echo "Done: $done_text"
    echo "Next: $next_text"
    [ -z "$cmd" ] || echo "Next command: $cmd"
    echo "Commits since the base:"
    git -C "$GIT_ROOT" log --oneline "$base..HEAD" 2>/dev/null | head -8 | cut -c1-72
    local ch; ch="$(git -C "$GIT_ROOT" diff --name-only "$base...HEAD" 2>/dev/null | tr -d '\r' | head -15 | tr '\n' ' ')"
    [ -z "$ch" ] || echo "Changed files: ${ch% }"
    # Read before: open them again only to change them. The findings the agent named go first.
    [ -z "$readtxt" ] || echo "Findings: $readtxt"
    local rd; rd="$(handoff_reads "$name" | tr '\n' ' ')"
    [ -z "$rd" ] || echo "Files already read (open one again only to change it): ${rd% }"
    # The record, not the agent's memory: the last green runs of this branch from .warmd/run/runs.log (lib/core.sh run_log).
    # While the code stays the same warmd answers the same run from its green cache, the next agent need not run it again.
    local shas g; shas=" $(git -C "$GIT_ROOT" rev-list --abbrev-commit "$base..HEAD" 2>/dev/null | tr '\n' ' ') $(git -C "$GIT_ROOT" rev-parse --short HEAD) "
    g="$(awk -F'\t' -v s="$shas" '$3 == 0 && index(s, " " $2 " ") {print "- " $4 " " $5 ": green at " $2 ", " $1}' "$RUN/runs.log" 2>/dev/null | tail -5)"
    if [ -n "$g" ]; then echo "Green runs (recorded by warmd; same code answers from the cache):"; echo "$g"
    else echo "Green runs: none recorded on this branch"; fi
    # The last run red: its command and its error lines, so the next agent starts at the failure, not with a rerun
    local lr; lr="$(tail -1 "$RUN/runs.log" 2>/dev/null)"
    if [ -n "$lr" ] && [ "$(printf '%s' "$lr" | cut -f3)" != 0 ]; then
      echo "Last run red: warmd $(printf '%s' "$lr" | cut -f4) $(printf '%s' "$lr" | cut -f5) (exit $(printf '%s' "$lr" | cut -f3) at $(printf '%s' "$lr" | cut -f2)), log $(native_path "$RUN/last.log")"
      [ -f "$RUN/last.log" ] && summarize_errors "$RUN/last.log" | head -8 | sed 's/^/    /'
    fi
  } >> "$note"
  model="$(tier_model "$tier")"
  echo "AGENT $name: subagent_type=$(task_agent "$tier" "$task") model=$model prompt=\"Read $task, then $(native_path "$note"): it lists the files already read, the last red run and the next command; continue from there, open a listed file only to change it, do not redo finished work.$(agent_state "$GIT_ROOT")\""
}
