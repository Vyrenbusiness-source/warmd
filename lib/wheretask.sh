# warmd where-task: the worktree a task works in. split reuses free worktrees under the folder names of older tasks
# (task ton-abgleich lived in folder einsatz-auftraege), so the folder name says nothing and callers grepped
# git worktree list for the branch. One git call, the path in the Windows form an agent's cd takes.
reg where-task "warmd where-task [name]       the worktree of a task (its folder may carry an older task's name); without name every task" where_task

where_task() {
  detect_project; need_git
  local name="${1:-}" l p="" b tf n=0
  while IFS= read -r l; do
    case "$l" in
      "worktree "*) p="${l#worktree }";;
      "branch refs/heads/warmd/"*)
        b="${l#branch refs/heads/warmd/}"
        if [ -z "$name" ]; then printf '%s\t%s\n' "$b" "$(native_path "$p")"; n=$((n+1))
        elif [ "$b" = "$name" ]; then native_path "$p"; return 0; fi;;
    esac
  done < <(git -C "$GIT_ROOT" worktree list --porcelain 2>/dev/null | tr -d '\r')
  if [ -z "$name" ]; then [ $n -gt 0 ] || echo "no task worktrees (no branch warmd/<name> is checked out)"; return 0; fi
  # A read-only task (files: none) works in the shared checkout: its task file names the folder
  tf="$STATE/tasks/$name.md"
  if [ -f "$tf" ]; then
    p="$(sed -n '1s/.*cd "\([^"]*\)".*/\1/p' "$tf")"
    [ -n "$p" ] && [ -d "$p" ] && { echo "$p"; return 0; }
  fi
  echo "FAIL no worktree holds warmd/$name and no task file names one"; return 1
}
