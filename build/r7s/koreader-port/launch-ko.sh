#!/bin/sh
# Start KOReader in front of the user, in the stock-UI (B) path.
#
# The screen belongs to whoever paints last, and qpe keeps painting, so qpe has
# to be frozen -- otherwise the stock UI redraws over KOReader. Freezing is
# exactly what the resident route would do, so this doubles as a rehearsal of
# it.
#
# Safety rails, in order of importance:
#   * qpe is thawed by a detached watchdog no matter how this script ends. A
#     frozen qpe next to a wedged KOReader is a dead panel, and the watchdog is
#     the only thing that survives a lost telnet session.
#   * grab is left OFF. Its A/B has never run on the device, and its failure
#     mode is the bad one: a D-state process never closes the fd, so the grab
#     outlives kill -9 and touch stays dead until a power cycle. qpe frozen
#     plus touch broadcast is what we want for a UI check anyway -- evdev
#     delivers to every reader, so KOReader still gets the taps and the side
#     keys; qpe merely accumulates them and replays them on thaw.
#   * the frontlight is set to 204, the driver level that the stock
#     qpe.conf Brightness=80 maps to, because the device is often found
#     dimmed to 4 and a dark panel makes an eye check impossible.
#   * a book is opened, since "reader with a document" is the state the side
#     keys and the frontlight menu are meant to be checked in.
LOG=/user/r7s_ko_session.log
KO=/user/koreader
KOPORT=/tmp/ko-port
BOOKFILE=/user/ko_book_path.txt
WATCHDOG=${WATCHDOG:-2400}
: >"$LOG"
say() { echo "$*" >>"$LOG"; }

qpepid=""
for d in /proc/[0-9]*; do
    [ "$(cat "$d/comm" 2>/dev/null)" = "qpe" ] && qpepid="${d#/proc/}"
done
say "== launch $(date) qpe=${qpepid:-none} watchdog=${WATCHDOG}s =="

$KO/luajit $KOPORT/r7s-frontlight.lua set 204 >>"$LOG" 2>&1
say "frontlight -> 204"

# Unconditional thaw, detached so it outlives this script and this telnet.
(
    sleep "$WATCHDOG"
    [ -n "$qpepid" ] && kill -CONT "$qpepid" 2>/dev/null
    echo "$(date) watchdog thaw qpe=$qpepid" >>"$LOG"
) &
wd=$!

if [ -n "$qpepid" ]; then
    kill -STOP "$qpepid" 2>/dev/null
    say "froze qpe $qpepid state=$(awk '{print $3}' /proc/$qpepid/stat 2>/dev/null)"
fi

book=""
[ -s "$BOOKFILE" ] && book="$(cat "$BOOKFILE")"
say "book=$book"

cd "$KO" || exit 1
if [ -n "$book" ]; then
    ./koreader-launch.sh "$book" >/tmp/ko_session_out.log 2>&1 &
else
    ./koreader-launch.sh >/tmp/ko_session_out.log 2>&1 &
fi
kpid=$!
say "koreader pid=$kpid"

# Watch the process and thaw qpe as soon as KOReader is gone, so the stock UI
# comes back on its own.
while kill -0 "$kpid" 2>/dev/null; do
    sleep 5
done
say "koreader exited at $(date)"
sleep 2
if [ -n "$qpepid" ]; then
    kill -CONT "$qpepid" 2>/dev/null
    say "thawed qpe $qpepid state=$(awk '{print $3}' /proc/$qpepid/stat 2>/dev/null)"
fi
kill $wd 2>/dev/null
say "== end $(date) =="
