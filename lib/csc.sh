# warmd csc: compile the C# of a Unity checkout without an editor. A worktree had no Library and no editor of its own, so
# agents checked their code "in their heads" and the lead compiled after the merge. Unity writes one compiler response file
# per assembly (Library/Bee/artifacts/<dag>/<Assembly>.rsp): references, defines, analyzers and sources, exactly what the
# editor passes to Roslyn. warmd takes those of this checkout's Library, or of the base checkout's when this one has none,
# puts this checkout's sources in, and runs the Roslyn that ships with the editor (Data/DotNetSdkRoslyn, Data/NetCoreRuntime).
# Compiled: the assemblies the change touches, then every project assembly that references one of them (against the
# fresh reference assemblies). Output goes to a temp folder, nothing in the Library changes. Errors only, as file:line.
reg csc "warmd csc [assembly...]      Unity: compile the changed C# with the editor's Roslyn against the Library, no editor needed (worktrees)" csc_main

# csc_lib_r: REPLY = the project folder whose Library holds the response files (this one, else the base checkout's),
# CSC_DAG = the artifacts folder with the newest response files.
# The newest of both: a worktree's Library is a copy from its split and misses assemblies added on the base since.
csc_lib_r() {
  local p d best="" bestp="" main="" l
  if [ -n "${GIT_ROOT:-}" ]; then
    main="$(git -C "$GIT_ROOT" worktree list --porcelain 2>/dev/null | tr -d '\r' | sed -n '1s/^worktree //p')"
    l="$(rel_project 2>/dev/null)"; [ -n "$main" ] && main="$main${l:+/$l}"
  fi
  for p in "$PROJECT" "$main"; do
    [ -n "$p" ] || continue
    for d in "$p"/Library/Bee/artifacts/*.dag; do
      compgen -G "$d/*.rsp" >/dev/null || continue
      if [ -z "$best" ] || [ "$d" -nt "$best" ]; then best="$d"; bestp="$p"; fi
    done
  done
  [ -n "$best" ] || return 1
  REPLY="$bestp"; CSC_DAG="$best"
}

# csc_asm_of <relative .cs path> -> REPLY = its assembly: the name of the nearest .asmdef above it (or the assembly an .asmref
# points to by name), else Assembly-CSharp, Assembly-CSharp-Editor under an Editor folder.
csc_asm_of() {
  local d="${1%/*}" f n re='"(name|reference)"[[:space:]]*:[[:space:]]*"([^"]+)"'
  [ "$d" = "$1" ] && d=""
  while [ -n "$d" ]; do
    for f in "$PROJECT/$d"/*.asmdef "$PROJECT/$d"/*.asmref; do
      [ -f "$f" ] || continue
      n="$(tr -d '\r\n' < "$f")"
      if [[ $n =~ $re ]]; then REPLY="${BASH_REMATCH[2]}"; [[ $REPLY == GUID:* ]] && REPLY=""; [ -n "$REPLY" ] && return 0; fi
    done
    [[ $d == */* ]] && d="${d%/*}" || d=""
  done
  case "/$1" in */Editor/*) REPLY=Assembly-CSharp-Editor;; *) REPLY=Assembly-CSharp;; esac
}

csc_main() {
  detect_project
  [ "$KIND" = unity ] || { echo "FAIL warmd csc is for Unity projects (ProjectSettings/ProjectVersion.txt)"; return 2; }
  local lib dag data dotnet cscdll tmp base f a t want=() order=() done_l=" " out rc errs=0 n=0 l r p pend more
  csc_lib_r || { echo "FAIL no compiler response files: neither this checkout nor the base checkout has Library/Bee/artifacts/*.dag/*.rsp. Open the project once in the editor"; return 2; }
  lib="$REPLY"; dag="$CSC_DAG"
  data="$(dirname "$(unity_csc_exe)")/Data"
  dotnet="$data/NetCoreRuntime/dotnet"; [ -f "$dotnet.exe" ] && dotnet="$dotnet.exe"
  cscdll="$data/DotNetSdkRoslyn/csc.dll"
  [ -f "$cscdll" ] && [ -f "$dotnet" ] || { echo "FAIL the editor's Roslyn not found under $(native_path "$data") (DotNetSdkRoslyn, NetCoreRuntime); set WARMD_UNITY"; return 2; }
  # Which assemblies: the named ones, else those of every .cs file changed against the base (committed, staged, new)
  local -A seen=() ref=() sel=()
  if [ $# -gt 0 ]; then want=("$@")
  else
    base="$(git -C "$PROJECT" merge-base HEAD "$(base_branch)" 2>/dev/null)"
    while IFS= read -r f; do
      f="${f%$'\r'}"; [ -n "$f" ] || continue
      csc_asm_of "$f"; [ -n "${seen[$REPLY]:-}" ] || { seen[$REPLY]=1; want+=("$REPLY"); }
    done < <( { [ -z "$base" ] || git -C "$PROJECT" diff --relative --name-only --diff-filter=d "$base" -- '*.cs'; git -C "$PROJECT" ls-files --others --exclude-standard -- '*.cs'; } 2>/dev/null | sort -u)
  fi
  [ ${#want[@]} -gt 0 ] || { echo "OK csc: no C# changed against $(base_branch)"; return 0; }
  for a in "${want[@]}"; do
    [ -f "$dag/$a.rsp" ] && sel[$a]=1 || echo "WARN csc: no response file for $a (a new assembly is known to the editor only after it compiled it once): not checked"
  done
  # Every project assembly (sources under Assets/ or Packages/) that references a selected one is compiled after it
  for f in "$dag"/*.rsp; do
    a="${f##*/}"; a="${a%.rsp}"; [[ $a == *.mvfrm ]] && continue
    grep -qE '^"(Assets|Packages)/' "$f" || continue
    ref[$a]="$(sed -n 's#^-r:".*/\([^/"]*\)\.ref\.dll"$#\1#p' "$f" | tr '\n' ' ')"
  done
  more=1
  while [ $more = 1 ]; do
    more=0
    for a in "${!ref[@]}"; do
      [ -n "${sel[$a]:-}" ] && continue
      for t in ${ref[$a]}; do [ -n "${sel[$t]:-}" ] && { sel[$a]=1; more=1; break; }; done
    done
  done
  [ ${#sel[@]} -gt 0 ] || { echo "OK csc: nothing to compile (no response file for ${want[*]})"; return 0; }
  # Order: an assembly after every selected assembly it references
  pend=" ${!sel[*]} "
  while [ -n "${pend// /}" ]; do
    more=0
    for a in $pend; do
      r=1; for t in ${ref[$a]:-}; do [ -n "${sel[$t]:-}" ] && [[ $done_l != *" $t "* ]] && [ "$t" != "$a" ] && { r=0; break; }; done
      [ $r = 1 ] || continue
      order+=("$a"); done_l="$done_l$a "; pend="${pend/ $a / }"; more=1
    done
    [ $more = 1 ] || { for a in $pend; do order+=("$a"); done; break; }   # a cycle: the rest in any order
  done
  tmp="$(mktemp -d)"
  local P L T; P="$(native_path "$PROJECT")"; L="$(native_path "$lib")"; T="$(native_path "$tmp")"
  local bad=0; done_l=" "
  for a in "${order[@]}"; do
    # The response file with this checkout's sources: listed ones that still exist, plus changed files of this assembly
    {
      while IFS= read -r l || [ -n "$l" ]; do
        l="${l%$'\r'}"
        case "$l" in
          -out:*) echo "-out:\"$T/$a.dll\"";;
          -refout:*) echo "-refout:\"$T/$a.ref.dll\"";;
          '"Assets/'*|'"Packages/'*) p="${l#\"}"; p="${p%\"}"; [ -f "$PROJECT/$p" ] && echo "\"$P/$p\"";;
          '"Library/'*) p="${l#\"}"; echo "\"$L/$p";;
          -r:*|-analyzer:*|/additionalfile:*|-additionalfile:*)
            p="${l#*:}"; p="${p#\"}"; p="${p%\"}"; t="${p##*/}"; t="${t%.ref.dll}"
            if [[ $p == */artifacts/* && $p == *.ref.dll && $done_l == *" $t "* && -f "$tmp/$t.ref.dll" ]]; then echo "${l%%:*}:\"$T/$t.ref.dll\""
            elif [[ $p == [A-Za-z]:* || $p == /* ]]; then echo "$l"
            elif [[ $p == Assets/* || $p == Packages/* ]] && [ -f "$PROJECT/$p" ]; then echo "${l%%:*}:\"$P/$p\""
            else echo "${l%%:*}:\"$L/$p\""; fi;;
          *) echo "$l";;
        esac
      done < "$dag/$a.rsp"
      while IFS= read -r f; do
        f="${f%$'\r'}"; [ -n "$f" ] && [ -f "$PROJECT/$f" ] || continue
        grep -qxF "\"$f\"" "$dag/$a.rsp" && continue
        csc_asm_of "$f"; [ "$REPLY" = "$a" ] && echo "\"$P/$f\""
      done < <( { [ -z "${base:-}" ] || git -C "$PROJECT" diff --relative --name-only --diff-filter=A "$base" -- '*.cs'; git -C "$PROJECT" ls-files --others --exclude-standard -- '*.cs'; } 2>/dev/null | sort -u)
    } > "$tmp/$a.rsp"
    out="$(cd "$PROJECT" && "$dotnet" "$cscdll" -nologo "@$T/$a.rsp" 2>&1)"; rc=$?
    n=$((n + 1))
    if [ $rc != 0 ]; then
      l="$(printf '%s\n' "$out" | tr -d '\r' | grep -E 'error [A-Z]+[0-9]+' | sed "s#^$P/##" | awk '!s[$0]++')"
      [ -n "$l" ] || l="$(printf '%s\n' "$out" | tr -d '\r' | tail -3)"
      printf '%s\n' "$l" | head -20 | cut -c1-240
      errs=$((errs + $(printf '%s\n' "$l" | grep -c 'error ')))
      echo "FAIL csc $a"; bad=$((bad + 1))
      continue   # its dependents compile against the base's reference assembly
    fi
    done_l="$done_l$a "
  done
  [ "${WARMD_CSC_KEEP:-0}" = 1 ] && echo "(kept: $T)" || rm -rf "$tmp"
  if [ $bad -gt 0 ]; then
    echo "FAIL csc: $errs errors, $bad of $n assemblies red (Unity's Roslyn, references from $(native_path "$lib")/Library)"; return 1
  fi
  echo "OK csc: $n assemblies compiled without errors: ${order[*]} (Unity's Roslyn, references from $(native_path "$lib")/Library, no editor)"
}

# The editor binary whose Data folder holds Roslyn: WARMD_UNITY, else the Hub folder of the project's version
unity_csc_exe() {
  if [ -n "${WARMD_UNITY:-}" ]; then echo "$WARMD_UNITY"; return; fi
  local v; v="$(sed -n 's/^m_EditorVersion: //p' "$PROJECT/ProjectSettings/ProjectVersion.txt" 2>/dev/null | tr -d '\r')"
  case "$OS" in
    win) echo "/c/Program Files/Unity/Hub/Editor/$v/Editor/Unity.exe";;
    mac) echo "/Applications/Unity/Hub/Editor/$v/Unity.app/Contents/MacOS/Unity";;
    *) echo "$HOME/Unity/Hub/Editor/$v/Editor/Unity";;
  esac
}
