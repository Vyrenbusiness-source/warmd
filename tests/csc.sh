#!/usr/bin/env bash
# warmd csc: a Unity worktree's C# compiled without an editor, from the response files of the newest Library (the base's
# when the worktree's copy is older), with this checkout's sources: changed assemblies first, then the project assemblies
# that reference them against the fresh reference assembly. A stub stands in for the editor's dotnet and Roslyn.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WARMD="$HERE/bin/warmd"
TMP="$(mktemp -d)"
command -v cygpath >/dev/null 2>&1 && TMP="$(cygpath -u "$(cygpath -l -m "$TMP")")"
export XDG_CACHE_HOME="$TMP/cache" WARMD_NO_RAM_WAIT=1
fails=0
ok() { echo "ok   $1"; }
no() { echo "FAIL $1"; fails=$((fails+1)); }
expect() { if printf '%s\n' "$3" | grep -qE -- "$2"; then ok "$1"; else no "$1: wanted /$2/, got: $(printf '%s\n' "$3" | head -6)"; fi; }

# Stub editor: Data/NetCoreRuntime/dotnet <csc.dll> -nologo @rsp. A source with BROKEN is an error, every run is logged
# with its response file, -refout gets a file.
E="$TMP/editor"; mkdir -p "$E/Data/NetCoreRuntime" "$E/Data/DotNetSdkRoslyn"; : > "$E/Data/DotNetSdkRoslyn/csc.dll"; : > "$E/Unity"
cat > "$E/Data/NetCoreRuntime/dotnet" <<'STUB'
#!/usr/bin/env bash
rsp="${3#@}"; command -v cygpath >/dev/null 2>&1 && rsp="$(cygpath -u "$rsp")"
log="$(dirname "$0")/../../calls"; { echo "== $rsp"; cat "$rsp"; } >> "$log"
rc=0
while IFS= read -r l; do
  case "$l" in
    -refout:*) p="${l#-refout:\"}"; p="${p%\"}"; command -v cygpath >/dev/null 2>&1 && p="$(cygpath -u "$p")"; : > "$p";;
    \"*) p="${l#\"}"; p="${p%\"}"; q="$p"; command -v cygpath >/dev/null 2>&1 && q="$(cygpath -u "$p")"
      [ -f "$q" ] || { echo "$p: error CS2001: Source file could not be found"; rc=1; continue; }
      grep -q BROKEN "$q" && { echo "$p(3,5): error CS0103: The name 'x' does not exist"; rc=1; };;
  esac
done < "$rsp"
exit $rc
STUB
chmod +x "$E/Data/NetCoreRuntime/dotnet"
export WARMD_UNITY="$E/Unity"

U="$TMP/u"; mkdir -p "$U/ProjectSettings" "$U/Assets/Core" "$U/Assets/Game" "$U/Assets/Other"; cd "$U" || exit 1
printf 'm_EditorVersion: 6000.0.0f1\n' > ProjectSettings/ProjectVersion.txt
printf '{ "name": "My.Core" }\n' > Assets/Core/My.Core.asmdef
printf '{ "name": "My.Game", "references": ["My.Core"] }\n' > Assets/Game/My.Game.asmdef
for f in Core/A Core/Gone Game/G Other/O; do printf 'class %s {}\n' "${f##*/}" > "Assets/$f.cs"; done
git init -q -b main .; git config user.name t; git config user.email t@example.com; git config core.autocrlf false
printf '.warmd\nLibrary\n' > .gitignore; git add -A; git commit -qm init
D="$U/Library/Bee/artifacts/1900b0aE.dag"; mkdir -p "$D"
printf -- '-target:library\n-out:"Library/Bee/artifacts/1900b0aE.dag/My.Core.dll"\n-refout:"Library/Bee/artifacts/1900b0aE.dag/My.Core.ref.dll"\n-r:"Library/PackageCache/x/Lib.dll"\n-define:UNITY_64\n"Assets/Core/A.cs"\n"Assets/Core/Gone.cs"\n/additionalfile:"Library/Bee/artifacts/1900b0aE.dag/My.Core.UnityAdditionalFile.txt"\n' > "$D/My.Core.rsp"
printf -- '-target:library\n-out:"Library/Bee/artifacts/1900b0aE.dag/My.Game.dll"\n-refout:"Library/Bee/artifacts/1900b0aE.dag/My.Game.ref.dll"\n-r:"Library/Bee/artifacts/1900b0aE.dag/My.Core.ref.dll"\n"Assets/Game/G.cs"\n' > "$D/My.Game.rsp"
printf -- '-target:library\n-out:"Library/Bee/artifacts/1900b0aE.dag/Assembly-CSharp.dll"\n"Assets/Other/O.cs"\n' > "$D/Assembly-CSharp.rsp"

# A worktree without a Library: a new file in My.Core, one deleted
W="$TMP/wt"; git worktree add -q -b warmd/core "$W"; cd "$W" || exit 1
printf 'class New {}\n' > Assets/Core/New.cs; git rm -q Assets/Core/Gone.cs; git add -A; git commit -qm core
: > "$E/calls"
out="$("$WARMD" csc 2>&1)"; rc=$?
expect "a worktree without Library compiles against the base's" '^OK csc: 2 assemblies compiled without errors: My.Core My.Game' "$out"
[ $rc = 0 ] && ok "green exits 0" || no "csc exit $rc"
calls="$(cat "$E/calls")"
WN="$(cd "$W" && pwd -W 2>/dev/null || pwd)"; UN="$(cd "$U" && pwd -W 2>/dev/null || pwd)"
expect "sources come from the worktree" "^\"$WN/Assets/Core/A.cs\"$" "$calls"
expect "a new file of the assembly is compiled too" "^\"$WN/Assets/Core/New.cs\"$" "$calls"
case "$calls" in *Gone.cs*) no "a deleted file is still compiled";; *) ok "a deleted file is left out";; esac
expect "references come from the base's Library" "^-r:\"$UN/Library/PackageCache/x/Lib.dll\"$" "$calls"
expect "the dependent compiles against the fresh reference assembly" '^-r:".*/My\.Core\.ref\.dll"$' "$(sed -n '/My.Game.rsp/,$p' "$E/calls" | grep My.Core.ref)"
case "$(sed -n '/My.Game.rsp/,$p' "$E/calls" | grep My.Core.ref)" in *"$UN/Library"*) no "My.Game used the base's My.Core reference";; *) ok "not the base's copy of it";; esac
case "$calls" in *Assembly-CSharp*) no "an untouched assembly that references nothing changed was compiled";; *) ok "untouched assemblies are skipped";; esac
[ ! -e "$UN/Library/Bee/artifacts/1900b0aE.dag/My.Core.dll" ] && ok "nothing is written into the Library" || no "output landed in the Library"

printf 'class A { void f() { BROKEN; } }\n' > Assets/Core/A.cs
out="$("$WARMD" csc 2>&1)"; rc=$?
expect "a compile error is named as project path and line" '^Assets/Core/A\.cs\(3,5\): error CS0103' "$out"
expect "the red assembly and the summary" '^FAIL csc: 1 errors, 1 of 2 assemblies red' "$out"
[ $rc = 1 ] && ok "red exits 1" || no "red csc exit $rc"
git checkout -q -- Assets/Core/A.cs

out="$(cd "$U" && "$WARMD" csc 2>&1)"
expect "the base checkout without changes compiles nothing" '^OK csc: no C# changed' "$out"
out="$(cd "$U" && "$WARMD" csc Assembly-CSharp 2>&1)"
expect "a named assembly is compiled" '^OK csc: 1 assemblies compiled without errors: Assembly-CSharp' "$out"

cd "$HERE" || exit 1
rm -rf "$TMP" 2>/dev/null
echo; [ $fails = 0 ] && echo "csc: all green" || echo "csc: $fails failed"
exit $fails
