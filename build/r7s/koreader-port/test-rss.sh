#!/bin/sh
# Measure KOReader's own resident footprint on the R7s, in the stock-UI (B) path.
#
# Why: the "keep both readers resident" route is gated on RAM, and nobody has
# ever recorded what KOReader itself costs here. The stock family is measured
# separately (PROGRESS.md, 2026-10-20: 277812 kB = 29.5% of 940884 kB); this
# script answers the other half.
#
# Shape of the experiment, and why each part is there:
#   * qpe is SIGSTOPped first, because that is the state the resident route
#     would run KOReader in, and because otherwise both processes paint the same
#     disp layer. A detached watchdog thaws qpe after 240 s no matter what --
#     a frozen qpe plus a wedged KOReader is otherwise a dead panel.
#   * grab is forced OFF (KO_DONT_GRAB_INPUT=1). Grab is irrelevant to a memory
#     reading, and its failure mode is the bad one: a D-state process never
#     closes the fd, so touch stays dead until a reboot.
#   * a book is opened if one exists, because "reader with a document loaded" is
#     the number that matters, not "file manager".
#   * the frontlight is set to 204 first: the device is often found dimmed to 4
#     by the sleep path, and a dark panel makes any human check impossible.
#
# Writes /user/r7s_ko_rss.log. samples = 24 x 5 s = 120 s.
LOG=/user/r7s_ko_rss.log
KO=/user/koreader
KOPORT=/tmp/ko-port
: >"$LOG"
say() { echo "$*" >>"$LOG"; }

qpepid=""
for d in /proc/[0-9]*; do
    [ "$(cat "$d/comm" 2>/dev/null)" = "qpe" ] && qpepid="${d#/proc/}"
done

family_rss() {
    t=0
    for d in /proc/[0-9]*; do
        case "$(cat "$d/comm" 2>/dev/null)" in
            qpe|bookreader|quicklauncher|obooktrackdraw)
                r=$(awk '/VmRSS/{print $2}' "$d/status" 2>/dev/null)
                t=$((t + ${r:-0}))
                ;;
        esac
    done
    echo $t
}

ko_rss() {
    t=0
    det=""
    for d in /proc/[0-9]*; do
        cmd=$(tr '\0' ' ' <"$d/cmdline" 2>/dev/null)
        case "$cmd" in
            *reader.lua*)
                r=$(awk '/VmRSS/{print $2}' "$d/status" 2>/dev/null)
                st=$(awk '{print $3}' "$d/stat" 2>/dev/null)
                t=$((t + ${r:-0}))
                det="$det ${d#/proc/}:${r:-?}:${st:-?}"
                ;;
        esac
    done
    echo "$t|$det"
}

say "== start $(date) up=$(cut -d' ' -f1 /proc/uptime) qpe=${qpepid:-none} =="
awk '/MemTotal|MemFree|MemAvailable|Cached/{printf "%s %s %s | ", $1, $2, $3} END{print ""}' /proc/meminfo >>"$LOG"
say "baseline family_rss_kb=$(family_rss)"

book=""
for ext in epub txt mobi pdf; do
    b=$(find /user -maxdepth 5 -type f -name "*.$ext" 2>/dev/null | head -1)
    if [ -n "$b" ]; then book="$b"; break; fi
done
say "book=${book:-<none, file manager only>}"

# The device is often found dimmed to 4; the vendor-configured level is
# qpe.conf Brightness=80 -> driver 204. 204 is what the human checks need, and
# it is also the value the stock UI would set, so it is left in place at the end
# on purpose -- 4 is the unexplained state, not the desired one.
$KO/luajit $KOPORT/r7s-frontlight.lua set 204 >>"$LOG" 2>&1
say "frontlight set to 204 (qpe.conf Brightness=80 -> round(80*255/100))"

# Unconditional thaw. Detached so it outlives this script.
(
    sleep 240
    [ -n "$qpepid" ] && kill -CONT "$qpepid" 2>/dev/null
    echo "$(date) watchdog thaw qpe=$qpepid" >>"$LOG"
) &
wd=$!

if [ -n "$qpepid" ]; then
    kill -STOP "$qpepid" 2>/dev/null
    say "froze qpe $qpepid state=$(awk '{print $3}' /proc/$qpepid/stat 2>/dev/null)"
fi

cd "$KO" || exit 1
# The book path holds Chinese characters, so it must stay quoted end to end.
KO_DONT_GRAB_INPUT=1 ./koreader-launch.sh "$book" >/tmp/ko_rss_out.log 2>&1 &
kpid=$!
say "launched pid=$kpid (grab forced off) book_quoted=yes"

i=0
while [ $i -lt 24 ]; do
    sleep 5
    i=$((i + 1))
    r=$(ko_rss)
    av=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
    say "t=$((i * 5))s up=$(cut -d' ' -f1 /proc/uptime) ko_rss_kb=${r%%|*} memavail=$av${r#*|}"
done

say "stop: TERM to $kpid"
kill $kpid 2>/dev/null
sleep 3
left=$(ko_rss)
if [ "${left%%|*}" != "0" ]; then
    say "still alive after TERM -> KILL"
    kill -9 $kpid 2>/dev/null
    sleep 2
    left=$(ko_rss)
fi
say "after kill: ko_rss_kb=${left%%|*}${left#*|}"

if [ -n "$qpepid" ]; then
    kill -CONT "$qpepid" 2>/dev/null
    say "thawed qpe $qpepid state=$(awk '{print $3}' /proc/$qpepid/stat 2>/dev/null)"
fi
kill $wd 2>/dev/null

say "== end $(date) family_rss_kb=$(family_rss) =="
say "ko_out_head: $(head -3 /tmp/ko_rss_out.log 2>/dev/null | tr '\n' ' ')"
