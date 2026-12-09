#!/bin/sh
# Second RSS run, with proof that a document is actually open.
#
# The first run logged "opening file ..." and then nothing, and the shell had
# mangled the Chinese file name, so it was not possible to tell whether a book
# was really rendered or whether the file manager was the whole story. Two
# fixes:
#   * pick the largest epub by parsing `ls -l`, and keep its path in a file so
#     the name never has to survive a shell round trip;
#   * list the KOReader process's open file descriptors while it runs. A
#     document that is really being read shows up there as an open fd on the
#     book file -- that is the difference between "said it opened it" and
#     "has it open".
LOG=/user/r7s_ko_rss2.log
KO=/user/koreader
KOPORT=/tmp/ko-port
BOOKFILE=/user/ko_book_path.txt
: >"$LOG"
say() { echo "$*" >>"$LOG"; }

qpepid=""
for d in /proc/[0-9]*; do
    [ "$(cat "$d/comm" 2>/dev/null)" = "qpe" ] && qpepid="${d#/proc/}"
done

ko_pid() {
    for d in /proc/[0-9]*; do
        cmd=$(tr '\0' ' ' <"$d/cmdline" 2>/dev/null)
        case "$cmd" in *reader.lua*) echo "${d#/proc/}"; return;; esac
    done
}

family_rss() {
    t=0
    for d in /proc/[0-9]*; do
        case "$(cat "$d/comm" 2>/dev/null)" in
            qpe|bookreader|quicklauncher|obooktrackdraw)
                t=$((t + $(awk '/VmRSS/{print $2}' "$d/status" 2>/dev/null)))
                ;;
        esac
    done
    echo $t
}

# Largest epub, by byte size, with the path kept in a file.
: >/tmp/ko_books.txt
find /user -maxdepth 6 -type f -name '*.epub' 2>/dev/null | while read -r f; do
    sz=$(ls -l "$f" 2>/dev/null | awk '{print $5}')
    echo "${sz:-0} $f" >>/tmp/ko_books.txt
done
sort -rn /tmp/ko_books.txt >/tmp/ko_books_sorted.txt 2>/dev/null
best=$(head -1 /tmp/ko_books_sorted.txt 2>/dev/null)
bsz=${best%% *}
bpath=${best#* }
say "books found: $(wc -l < /tmp/ko_books.txt 2>/dev/null) ; largest size=${bsz:-none}"

if [ -n "$bpath" ] && [ -f "$bpath" ]; then
    printf '%s' "$bpath" >"$BOOKFILE"
    say "book_bytes=$bsz book_saved_to=$BOOKFILE"
else
    say "no usable epub, falling back to the file manager"
fi

$KO/luajit $KOPORT/r7s-frontlight.lua set 204 >>"$LOG" 2>&1

(
    sleep 300
    [ -n "$qpepid" ] && kill -CONT "$qpepid" 2>/dev/null
    echo "$(date) watchdog thaw qpe=$qpepid" >>"$LOG"
) &
wd=$!

[ -n "$qpepid" ] && { kill -STOP "$qpepid" 2>/dev/null; say "froze qpe $qpepid"; }

cd "$KO" || exit 1
if [ -s "$BOOKFILE" ]; then
    KO_DONT_GRAB_INPUT=1 ./koreader-launch.sh "$(cat "$BOOKFILE")" >/tmp/ko_rss2_out.log 2>&1 &
else
    KO_DONT_GRAB_INPUT=1 ./koreader-launch.sh >/tmp/ko_rss2_out.log 2>&1 &
fi
kpid=$!
say "launched pid=$kpid"

i=0
while [ $i -lt 18 ]; do
    sleep 5
    i=$((i + 1))
    p=$(ko_pid)
    r=$(awk '/VmRSS/{print $2}' "/proc/$p/status" 2>/dev/null)
    av=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
    say "t=$((i * 5))s ko_pid=${p:-none} ko_rss_kb=${r:-0} memavail=$av"
done

p=$(ko_pid)
say "=== open fds of KOReader (pid ${p:-none}) ==="
if [ -n "$p" ]; then
    ls -l "/proc/$p/fd" 2>/dev/null | sed 's/.*-> //' | sort | uniq -c | sort -rn | head -20 >>"$LOG"
    say "--- fd pointing at a document? ---"
    ls -l "/proc/$p/fd" 2>/dev/null | grep -i -E 'epub|txt|pdf' >>"$LOG"
    say "--- fd count ---"
    ls "/proc/$p/fd" 2>/dev/null | wc -l >>"$LOG"
fi

say "=== ko log (non-ffi) ==="
grep -v -E 'ffi\.|lib_search|lib_basic|lib_version' /tmp/ko_rss2_out.log 2>/dev/null | tail -15 >>"$LOG"

kill $kpid 2>/dev/null
sleep 3
p=$(ko_pid)
if [ -n "$p" ]; then kill -9 $p 2>/dev/null; sleep 2; fi
say "after kill ko_pid=$(ko_pid)"

[ -n "$qpepid" ] && { kill -CONT "$qpepid" 2>/dev/null; say "thawed qpe $qpepid"; }
kill $wd 2>/dev/null
say "== end $(date) family_rss_kb=$(family_rss) =="
