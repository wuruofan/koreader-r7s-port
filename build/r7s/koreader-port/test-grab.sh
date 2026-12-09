#!/bin/sh
# A/B for the input grab switch, on the device, unattended, no taps.
#
# What it proves (and what it cannot):
#   * that libkoreader-input.so really does EVIOCGRAB when KO_DONT_GRAB_INPUT is
#     unset, and really does not when it is set -- using the shipped library,
#     not a stand-in;
#   * that the grab is per-node, which is how we find out whether enabling it
#     also takes the power key (event0) and the side keys (event2) away from qpe.
# It does not prove that KOReader keeps receiving events while holding the grab;
# that needs a human tap (tap the panel, page with the side keys).
#
# The holder is test-grab.lua, which never touches the framebuffer, so this can
# run with qpe alive. While the ON phase holds a node, qpe is starved of that
# node for a few seconds -- do not press anything during the window.
#
# Usage (device side):
#   sh /tmp/ko-port/test-grab.sh            # event3, event0, event2; 6 s each
#   sh /tmp/ko-port/test-grab.sh 10         # longer hold, for slow disks
#   NODES="/dev/input/event3" sh ...        # one node only
#
# Exit code: 0 all expectations met, 1 something deviated, 2 precondition bad.

set -u

KO="${KO:-/user/koreader}"
PORT="${PORT:-/tmp/ko-port}"
HOLD="${1:-6}"
NODES="${NODES:-/dev/input/event3 /dev/input/event0 /dev/input/event2}"
PROBE_WAIT=2          # how long the holder has been open before we probe
FAIL=0
PRE_BAD=0

cd "$KO" || { echo "FATAL: no $KO"; exit 2; }
[ -x ./luajit ] || { echo "FATAL: $KO/luajit missing"; exit 2; }
[ -f "$PORT/evgrab.lua" ] || { echo "FATAL: $PORT/evgrab.lua missing"; exit 2; }
[ -f "$PORT/test-grab.lua" ] || { echo "FATAL: $PORT/test-grab.lua missing"; exit 2; }

children=""
cleanup() {
    for p in $children; do kill "$p" 2>/dev/null; done
}
trap cleanup INT TERM EXIT

# Prints "ok" (nobody holds it) or "busy" (somebody does). Anything else is
# reported verbatim, because a failed open must not be read as "not grabbed".
probe() {
    out="$(./luajit "$PORT/evgrab.lua" "$1" 0 2>&1)"
    case "$out" in
        *"ok (nobody"*)      echo ok ;;
        *"EBUSY"*)           echo busy ;;
        *"OPEN_FAILED"*)     echo open_failed ;;
        *)                   echo "unexpected: $(echo "$out" | tr '\n' ' ')" ;;
    esac
}

expect() { # $1 label  $2 got  $3 want
    if [ "$2" = "$3" ]; then
        printf '  %-28s %-6s ok\n' "$1" "$2"
    else
        printf '  %-28s %-6s FAIL (want %s)\n' "$1" "$2" "$3"
        FAIL=$((FAIL + 1))
    fi
}

echo "== test-grab: hold=${HOLD}s probe_at=${PROBE_WAIT}s"
echo "== node list: $NODES"
for n in $NODES; do
    [ -e "$n" ] || { echo "== skip $n (absent)"; continue; }
    echo
    echo "-- $n"

    before="$(probe "$n")"
    if [ "$before" != "ok" ]; then
        echo "  baseline                    $before"
        echo "  ABORT: somebody already holds $n -- a stale KOReader/evgrab is"
        echo "         still alive (grab outlives kill -9 in D state; only reboot"
        echo "         or the owner's exit releases it). Not testing a dirty state."
        PRE_BAD=1
        continue
    fi
    echo "  baseline                    ok (clean)"

    # --- grab OFF: the variable is set, so the C open must not grab
    KO_DONT_GRAB_INPUT=1 ./luajit "$PORT/test-grab.lua" "$n" "$HOLD" >/tmp/r7s_grab_off.log 2>&1 &
    off_pid=$!
    children="$children $off_pid"
    sleep "$PROBE_WAIT"
    expect "sanity: holder alive (off)" "$(kill -0 "$off_pid" 2>/dev/null && echo yes || echo no)" yes
    expect "KO_DONT_GRAB_INPUT=1" "$(probe "$n")" ok
    wait "$off_pid" 2>/dev/null
    expect "after exit (off)" "$(probe "$n")" ok

    # --- grab ON: same holder, variable unset
    # ( subshell + unset, not `env -u`: busybox env may not have -u, and passing
    #   an empty value would still count as "set" for getenv() in the C code )
    ( unset KO_DONT_GRAB_INPUT; exec ./luajit "$PORT/test-grab.lua" "$n" "$HOLD" ) \
        >/tmp/r7s_grab_on.log 2>&1 &
    on_pid=$!
    children="$children $on_pid"
    sleep "$PROBE_WAIT"
    expect "sanity: holder alive (on)" "$(kill -0 "$on_pid" 2>/dev/null && echo yes || echo no)" yes
    expect "grab enabled" "$(probe "$n")" busy
    wait "$on_pid" 2>/dev/null
    expect "after exit (on)" "$(probe "$n")" ok

    echo "  holder(off): $(head -1 /tmp/r7s_grab_off.log 2>/dev/null)"
    echo "  holder(on):  $(head -1 /tmp/r7s_grab_on.log 2>/dev/null)"
done

echo
if [ "$PRE_BAD" = "1" ]; then
    echo "RESULT: PRECONDITION_FAILED (not a verdict on the switch)"
    exit 2
fi
if [ "$FAIL" = "0" ]; then
    echo "RESULT: PASS -- grab follows the switch, per node, and is released on exit"
    exit 0
fi
echo "RESULT: FAIL ($FAIL expectation(s) off)"
exit 1
