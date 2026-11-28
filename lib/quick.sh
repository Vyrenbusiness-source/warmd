# warmd quick: a small fix straight on the base branch of the shared checkout, no worktree, no agent. A correction of a
# few lines took 10 to 25 minutes through split (worktree, base merge, import copy, rules, a fresh engine per test,
# handoffs). quick holds the merge lock while it works (a split waits for it, merge_wait), runs one gate, commits on
# green and takes the change out again on red, so the base stays green for the merges after it. The change is kept as
# a patch either way. At most quick_lines changed lines (default 30): anything bigger is a task for warmd split.
reg quick "warmd quick \"<message>\" [-- <test command>]  commit a small change of the shared checkout after a green gate, roll it back on red" quick_main

quick_main() {
  detect_project; need_git
  local msg="" a dd=0 base l p rest n=0 lines=0 max="${CFG_quick_lines:-30}" stamp bk out rc t0 how
  local -a cmd=() tracked=() fresh=()
  for a in "$@"; do
    if [ $dd = 1 ]; then cmd+=("$a"); elif [ "$a" = -- ]; then dd=1; else msg="${msg:+$msg }$a"; fi
  done
  [ -n "$msg" ] || { echo "warmd quick \"<message>\" [-- <test command>]: commit message first"; return 2; }
  [ -d "$GIT_ROOT/.git" ] || { echo "FAIL quick works in the shared checkout; this is a worktree, commit here and merge it"; return 2; }
  base="$(base_branch)"
  [ "$(git -C "$GIT_ROOT" branch --show-current)" = "$base" ] || { echo "FAIL quick commits to $base only, this checkout is on $(git -C "$GIT_ROOT" branch --show-current)"; return 2; }
  [ -e "$GIT_ROOT/.git/MERGE_HEAD" ] && { echo "FAIL a merge is open in this checkout (warmd merge --continue first)"; return 2; }
  merge_wait || return 1
  merge_lock
  # The change: tracked edits and new files, without what an engine writes on its own (.uid, .import, .godot)
  while IFS= read -r l; do
    l="${l%$'\r'}"; p="${l:3}"; p="${p#\"}"; p="${p%\"}"
    case "$l" in
      "?? "*) case "$p" in *.uid|*.import|.godot/*|*/.godot/*|.warmd/*|*/.warmd/*) continue;; esac; fresh+=("$p");;
      R*" -> "*) tracked+=("${p%% -> *}" "${p#* -> }");;
      *) tracked+=("$p");;
    esac
  done < <(git -C "$GIT_ROOT" status --porcelain -uall 2>/dev/null)
  n=$(( ${#tracked[@]} + ${#fresh[@]} ))
  [ $n -gt 0 ] || { echo "FAIL nothing changed in $(native_path "$GIT_ROOT")"; return 2; }
  while IFS=$'\t' read -r a rest _; do [[ $a =~ ^[0-9]+$ ]] && lines=$((lines + a)); [[ $rest =~ ^[0-9]+$ ]] && lines=$((lines + rest)); done < <(git -C "$GIT_ROOT" diff HEAD --numstat 2>/dev/null)
  if [ ${#fresh[@]} -gt 0 ]; then
    while read -r a rest; do [ "$rest" = total ] || lines=$((lines + a)); done < <(cd "$GIT_ROOT" && wc -l -- "${fresh[@]}" 2>/dev/null)
  fi
  [ "$lines" -le "$max" ] || { echo "FAIL $lines changed lines in $n files, quick takes at most $max (quick_lines in warmd.conf): give it to an agent with warmd split"; return 2; }
  # Kept either way: the patch of the tracked edits and a copy of the new files
  printf -v stamp '%(%Y%m%d-%H%M%S)T' -1; bk="$STATE/quick/$stamp"; mkdir -p "$bk"
  git -C "$GIT_ROOT" diff HEAD --binary > "$bk/change.patch"
  [ ${#fresh[@]} -eq 0 ] || (cd "$GIT_ROOT" && tar -cf - -- "${fresh[@]}") | (cd "$bk" && mkdir -p new && cd new && tar -xf -)
  printf -v t0 '%(%s)T' -1
  if [ ${#cmd[@]} -gt 0 ]; then how="${cmd[*]}"; out="$(cd "$PROJECT" && WARMD_IN_MERGE=1 "${cmd[@]}" 2>&1)"; rc=$?
  elif [ -n "${CFG_gate:-}" ]; then how="gate=$CFG_gate"; out="$(WARMD_IN_MERGE=1 gate_script)"; rc=$?
  else how="warmd check"; out="$(cd "$PROJECT" && WARMD_IN_MERGE=1 bash "$WARMD_HOME/bin/warmd" check 2>&1)"; rc=$?; fi
  printf -v a '%(%s)T' -1; a=$((a - t0))
  if [ $rc = 0 ]; then
    git -C "$GIT_ROOT" add -A -- "${tracked[@]}" "${fresh[@]}" && git -C "$GIT_ROOT" commit -q -m "$msg" ${WARMD_TRAILER:+-m "$WARMD_TRAILER"} \
      || { echo "FAIL quick: green, but the commit failed; the change is still in the checkout"; return 1; }
    echo "OK quick $(git -C "$GIT_ROOT" rev-parse --short HEAD) \"$msg\": $lines lines in $n files, $how green in ${a}s, not pushed"
    return 0
  fi
  # Red: the change leaves the checkout, the base stays as it was before it
  local kept=${#fresh[@]}
  if [ ${#tracked[@]} -gt 0 ]; then
    local -A inhead=()   # a file added with git add or the target of a rename is not in HEAD: it goes like a new file
    while IFS= read -r l; do inhead[${l%$'\r'}]=1; done < <(git -C "$GIT_ROOT" ls-tree -r --name-only HEAD -- "${tracked[@]}" 2>/dev/null)
    git -C "$GIT_ROOT" reset -q -- "${tracked[@]}" 2>/dev/null
    for p in "${tracked[@]}"; do if [ -n "${inhead[$p]+x}" ]; then git -C "$GIT_ROOT" checkout -q HEAD -- "$p"; else fresh+=("$p"); fi; done
  fi
  [ ${#fresh[@]} -eq 0 ] || (cd "$GIT_ROOT" && rm -f -- "${fresh[@]}")
  echo "red: $(red_lines "$out")"
  echo "FAIL quick: $how red after ${a}s, the change is rolled back. Back with: git apply $(native_path "$bk/change.patch")$([ "$kept" = 0 ] || echo ", new files in $(native_path "$bk/new")")"
  return 1
}
