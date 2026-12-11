#!/usr/bin/env bash
# The heavy queue is first come, first served: runs that wait for a slot get it in the order they came, not by who polls
# first (a run queued at 14:26 starved for over 50 minutes while later ones went ahead).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WARMD="$HERE/bin/warmd"
TMP="$(mktemp -d)"
export XDG_CACHE_HOME="$TMP/cache" WARMD_NO_RAM_WAIT=1 WARMD_NO_DISK_CHECK=1 WARMD_QUEUE_POLL=1 WARMD_NOCACHE=1 WARMD_BASE=1
fails=0
ok() { echo "ok   $1"; }
no() { echo "FAIL $1"; fails=$((fails+1)); }

P="$TMP/p"; mkdir -p "$P"; cd "$P" || exit 1
git init -q -b main .; git config user.name t; git config user.email t@example.com
printf 'slots=1\ntest=sh -c '"'"'echo $NAME >> order.txt'"'"'\n' > warmd.conf; printf '.warmd\norder.txt\n' > .gitignore; git add -A; git commit -qm init
# Someone else holds the only slot
mkdir -p "$XDG_CACHE_HOME/warmd/slots/1"; sleep 120 & held=$!; echo "$held" > "$XDG_CACHE_HOME/warmd/slots/1/pid"; echo other > "$XDG_CACHE_HOME/warmd/slots/1/what"
pids=()
for n in a b c d; do
  NAME=$n "$WARMD" test > "$TMP/$n.out" 2>&1 & pids+=($!)
  for _ in $(seq 60); do grep -q 'queued' "$TMP/$n.out" 2>/dev/null && break; sleep 0.3; done
  sleep 1.2   # its ticket is older than the next one's by more than a poll
done
kill "$held" 2>/dev/null
for p in "${pids[@]}"; do wait "$p"; done
order="$(tr -d '\r\n' < order.txt 2>/dev/null)"
[ "$order" = abcd ] && ok "waiting runs take the slot in the order they came" || no "order $order, wanted abcd"
[ -z "$(ls "$XDG_CACHE_HOME/warmd/slots.queue" 2>/dev/null)" ] && ok "no ticket is left behind" || no "tickets left: $(ls "$XDG_CACHE_HOME/warmd/slots.queue")"

cd "$HERE" || exit 1
rm -rf "$TMP" 2>/dev/null
echo; [ $fails = 0 ] && echo "fifo: all green" || echo "fifo: $fails failed"
exit $fails
