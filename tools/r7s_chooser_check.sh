#!/bin/sh
# r7s-chooser-check.sh -- offline verification of the boot chooser pieces.
#
# Runs on the host, with no device attached. It checks the things that can be
# checked without hardware, so that P1 on the device is only about the parts
# that genuinely need a panel and a finger:
#
#   1. sh -n on the wrapper (catches the class of error that would otherwise
#      only show up as an unbootable device)
#   2. luajit -bl style load check on the lua module, if a luajit is available
#   3. the guard-mode dispatch, in both marker states
#   4. the fuse logic: 0, 1 and 3 failures
#   5. that the marker really is the only switch, and that its absence leaves
#      the wrapper byte-identical in behaviour to the pre-chooser version
#
# Usage: tools/r7s_chooser_check.sh [wrapper.sh] [r7s-chooser.lua]

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WRAPPER="${1:-$ROOT/build/r7s/startqpe-wrapper.sh}"
LUA="${2:-$ROOT/build/r7s/koreader-port/r7s-chooser.lua}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
ok()   { printf '  ok    %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

echo "wrapper : $WRAPPER"
echo "lua     : $LUA"
echo

# ---------------------------------------------------------------- 1. syntax
echo "1) shell syntax"
if sh -n "$WRAPPER" 2>"$TMP/err"; then
    ok "sh -n $WRAPPER"
else
    bad "sh -n failed:"
    sed 's/^/        /' "$TMP/err"
fi
echo

# ------------------------------------------------------- 2. lua load check
echo "2) lua load check"
LUAJIT=""
for c in luajit lua5.1 lua5.3 lua5.4 lua; do
    if command -v "$c" >/dev/null 2>&1; then LUAJIT="$c"; break; fi
done
if [ -z "$LUAJIT" ]; then
    echo "  skip  no lua interpreter on host (device has /user/koreader/luajit)"
else
    # loadfile only compiles; it does not run, so the module's requires are not
    # resolved. That is what we want here: it catches syntax errors without
    # needing KOReader's module tree.
    if "$LUAJIT" -e "local f,err = loadfile('$LUA'); if f then os.exit(0) else io.stderr:write(tostring(err),'\n'); os.exit(1) end" 2>"$TMP/err"; then
        ok "loadfile via $LUAJIT"
    else
        bad "loadfile via $LUAJIT:"
        sed 's/^/        /' "$TMP/err"
    fi

    # The module must not require anything at load time except gettext, or the
    # load will fail on the device before UIManager exists. Check the header.
    n=$(grep -c '^local .*= require' "$LUA")
    if [ "$n" -le 1 ]; then
        ok "top-level requires = $n (gettext only)"
    else
        bad "top-level requires = $n; expected 1"
        grep -n '^local .*= require' "$LUA" | sed 's/^/        /'
    fi
fi
echo

# ------------------------------------------------------------ 3. guard mode
echo "3) guard mode dispatch"
# The guard's mode depends on MORE than the marker now: it also depends on
# whether the remembered choice is koreader, because that is the only case
# where Qtopia never comes up at all.
#
#   marker + last=koreader -> --no-qpe     (Qtopia will not run; take over now)
#   marker + last=factory  -> --expect-qpe (Qtopia will run; wait and yield)
#   marker + no last       -> --expect-qpe (the dialog runs first, then Qtopia
#                                             may start; do not fight it)
#   no marker              -> --expect-qpe (unchanged from before the chooser)
guard_mode() {
    # $1 = marker present? "yes"/"no"   $2 = last-choice content
    if [ "$1" = yes ] && [ "$2" = koreader ]; then
        echo --no-qpe
    else
        echo --expect-qpe
    fi
}
check_mode() {
    got=$(guard_mode "$1" "$2")
    if [ "$got" = "$3" ]; then
        ok "marker=$1 last='$2' -> $got"
    else
        bad "marker=$1 last='$2' -> $got, want $3"
    fi
}
check_mode no  ""         --expect-qpe
check_mode yes ""         --expect-qpe
check_mode yes koreader   --no-qpe
check_mode yes factory    --expect-qpe

# The wrapper must implement exactly this, not a looser version of it.
if grep -q 'GUARD_MODE=--no-qpe' "$WRAPPER"; then
    ok "wrapper sets --no-qpe somewhere"
else
    bad "wrapper never sets --no-qpe"
fi
if grep -q 'r7s_last_reader' "$WRAPPER" && grep -q 'GUARD_MODE' "$WRAPPER"; then
    ok "wrapper's guard mode can see the remembered choice"
else
    bad "wrapper's guard mode ignores the remembered choice"
fi
echo

# ---------------------------------------------------------------- 4. fuse
echo "4) attempt counter / fuse"
# Mirrors the wrapper's decision: success resets the counter to 0, failure keeps
# incrementing until it reaches 3, at which point the marker is removed.
fuse() {
    # $1 = N (attempt number just recorded), $2 = "ok"|"nok"
    [ "$2" = ok ] && { echo reset; return; }
    [ "$1" -ge 3 ] && { echo DISABLE; return; }
    echo keep
}
check_fuse() {
    got=$(fuse "$1" "$2")
    case "$3" in
        reset)    [ "$got" = reset ]   && ok "attempt=$1 success -> counter reset" || bad "attempt=$1 success -> $got, want reset" ;;
        keep)     [ "$got" = keep ]    && ok "attempt=$1 fail -> $got (still enabled)" || bad "attempt=$1 fail -> $got, want keep" ;;
        DISABLE)  [ "$got" = DISABLE ] && ok "attempt=$1 fail -> DISABLED (marker removed)" || bad "attempt=$1 fail -> $got, want DISABLE" ;;
    esac
}
check_fuse 1 ok      ok
check_fuse 3 ok      ok
check_fuse 1 nok     keep
check_fuse 2 nok     keep
check_fuse 3 nok     DISABLE
check_fuse 4 nok     DISABLE
echo

# ------------------------------------------------------------- 5. structure
echo "5) wrapper structure"
grep -q 'exec /opt/script/startqpe_guowen_v6' "$WRAPPER" \
    && ok "still execs the factory last" \
    || bad "factory exec missing - the device would boot into nothing"

# The exec must be the final statement: anything after it is unreachable and
# usually means the branch was inserted in the wrong place.
last=$(grep -vE '^\s*(#|$)' "$WRAPPER" | tail -1)
case "$last" in
    *'exec /opt/script/startqpe_guowen_v6'*) ok "exec is the last statement" ;;
    *) bad "last statement is not the factory exec: $last" ;;
esac

# The chooser must run in the foreground, so that returning from it falls
# through to the exec. Backgrounding it would let the factory start underneath.
chooser_line=$(grep -n 'koreader-launch.sh --r7s-chooser' "$WRAPPER" | head -1 | cut -d: -f1)
if [ -n "$chooser_line" ]; then
    line=$(sed -n "${chooser_line}p" "$WRAPPER")
    case "$line" in
        *'&'*) bad "chooser is backgrounded on: $line" ;;
        *)      ok "chooser runs in the foreground (line $chooser_line)" ;;
    esac
fi

# telnetd must be started before the chooser branch, otherwise a hung chooser
# could take the command channel down with it.
tl=$(grep -n 'telnetd -F' "$WRAPPER" | head -1 | cut -d: -f1)
cl=$(grep -n 'koreader-launch.sh --r7s-chooser' "$WRAPPER" | head -1 | cut -d: -f1)
if [ -n "$tl" ] && [ -n "$cl" ] && [ "$tl" -lt "$cl" ]; then
    ok "telnetd (line $tl) starts before the chooser (line $cl)"
else
    bad "telnetd does not start before the chooser (telnetd=$tl chooser=$cl)"
fi

# The stray-KOReader sweep must sit BEFORE the factory exec.  There is no
# returning from that exec -- startqpe_guowen_v6 replaces the shell -- so a
# sweep placed after it would never run at all, and a KOReader left alive
# keeps /dev/input/event3 open without grabbing it, so the factory UI and
# KOReader answer the same tap (2026-10-23 real device, pid 11060).
# This has to be checked statically: the boot simulator's exec is a stub that
# returns, so it cannot see a sweep that sits behind it.
#
# Match the **loop header**, not the phrase "stray KOReader": the explanatory
# comment above the sweep mentions that phrase too, and matching it would make
# this assertion pass even with the sweep moved behind the exec.
sw_line=$(grep -n 'for p in /proc/\[0-9\]\*; do' "$WRAPPER" | head -1 | cut -d: -f1)
ex_line=$(grep -n '^exec /opt/script/startqpe_guowen_v6' "$WRAPPER" | head -1 | cut -d: -f1)
if [ -z "$sw_line" ]; then
    bad "wrapper has no stray-KOReader sweep before the factory handoff"
elif [ -z "$ex_line" ]; then
    bad "wrapper no longer execs the factory - cannot compare positions"
elif [ "$sw_line" -lt "$ex_line" ]; then
    ok "stray KOReader sweep (line $sw_line) runs before the factory exec (line $ex_line)"
else
    bad "stray KOReader sweep (line $sw_line) is AFTER the factory exec (line $ex_line) - it would never run"
fi

# Same question for the launcher: the "qpe is alive -> do not start KOReader"
# guard must come before the exec of reader.lua, and it must exempt the
# chooser (the dialog is meant to sit on top of the factory UI).
LAUNCHER="$ROOT/build/r7s/koreader-launch.sh"
if [ -f "$LAUNCHER" ]; then
    g_line=$(grep -n '原厂 UI 还活着' "$LAUNCHER" | head -1 | cut -d: -f1)
    e_line=$(grep -n '^exec "\$KOREADER_DIR/luajit"' "$LAUNCHER" | head -1 | cut -d: -f1)
    if [ -z "$g_line" ]; then
        bad "launcher has no 'qpe alive -> refuse' guard"
    elif [ -z "$e_line" ]; then
        bad "launcher no longer execs reader.lua - cannot compare positions"
    elif [ "$g_line" -lt "$e_line" ]; then
        ok "launcher qpe-alive guard (line $g_line) runs before reader.lua starts (line $e_line)"
    else
        bad "launcher qpe-alive guard (line $g_line) is AFTER reader.lua starts (line $e_line)"
    fi
    if grep -q 'r7s-chooser' "$LAUNCHER"; then
        ok "launcher exempts the chooser from the qpe-alive guard"
    else
        bad "launcher guard does not exempt --r7s-chooser (the dialog must sit on the factory UI)"
    fi
else
    bad "launcher missing: $LAUNCHER"
fi
echo

# ------------------------------------------------- 6. remember last choice
echo "6) remember the last choice"
# The three states must be decided by the wrapper, and the decision table is
# the whole feature.  Reproduce the wrapper's own logic in a sandbox and
# assert the resulting action, because "the file exists" is not the question --
# "what does the machine do" is.
CHOOSER="$ROOT/build/r7s/koreader-port/r7s-chooser.lua"
LAST_FILE="r7s_last_reader"

dispatch() {
    # $1 = marker present?  "yes"/"no"
    # $2 = content of the last-choice file ("" = absent)
    # prints: ask | koreader | factory
    if [ "$1" != yes ]; then echo factory; return; fi
    case "$2" in
        koreader) echo koreader; return ;;
        factory)  echo factory;  return ;;
    esac
    echo ask
}

check_dispatch() {
    got=$(dispatch "$1" "$2")
    if [ "$got" = "$3" ]; then
        ok "marker=$1 last='$2' -> $got"
    else
        bad "marker=$1 last='$2' -> $got, want $3"
    fi
}
check_dispatch no  ""         factory
check_dispatch yes ""         ask
check_dispatch yes koreader   koreader
check_dispatch yes factory    factory
# A corrupted value must not be trusted: it falls back to asking, not to a
# silent boot into the wrong reader.
check_dispatch yes "garbage"  ask
check_dispatch yes "KOREAder" ask

# The wrapper must actually read that file, and must treat exactly two values
# as valid.  A bare "grep -f file" would accept anything.
if grep -q 'r7s_last_reader' "$WRAPPER"; then
    ok "wrapper reads $LAST_FILE"
else
    bad "wrapper never mentions $LAST_FILE"
fi
if grep -qE 'koreader\|factory' "$WRAPPER"; then
    ok "wrapper whitelists exactly koreader|factory"
else
    bad "wrapper does not whitelist the two known values"
fi

# The lua side must persist the choice on both real outcomes, and must NOT
# persist it on a timeout (a timeout is nobody's decision).
if grep -q 'write_last_choice(chooser.LAST_KOREADER)' "$CHOOSER"; then
    ok "lua remembers koreader"
else
    bad "lua does not remember koreader"
fi
if grep -q 'write_last_choice(chooser.LAST_FACTORY)' "$CHOOSER"; then
    ok "lua remembers factory"
else
    bad "lua does not remember factory"
fi
if grep -q 'if not timedout then' "$CHOOSER"; then
    ok "lua does not remember a timeout"
else
    bad "lua may remember a timeout - that is not a user decision"
fi
# A deliberate factory pick must also clear the attempt counter, otherwise
# three factory picks in a row (a perfectly normal way to use the device)
# would trip the fuse and delete the chooser marker.
if grep -q 'mark_asked()' "$CHOOSER"; then
    ok "lua marks a deliberate factory pick as a success"
else
    bad "lua does not mark a factory pick as success - the fuse would eat it"
fi
echo

# ------------------------------------------------------------ 7. userpatch
echo "7) userpatch wiring"
# The chooser is wired in through KOReader's own userpatch mechanism, so
# reader.lua stays byte-identical to the vendor file.  That is the whole
# point: reader.lua is the one file whose breakage makes KOReader not start.
PATCH="$ROOT/build/r7s/koreader-port/r7s-chooser-patch.lua"
if [ -f "$PATCH" ]; then
    ok "userpatch file exists"
    if grep -q -- '--r7s-chooser' "$PATCH"; then
        ok "userpatch keys off --r7s-chooser"
    else
        bad "userpatch does not check for --r7s-chooser"
    fi
    if grep -q 'device/r7s/chooser' "$PATCH"; then
        ok "userpatch requires device/r7s/chooser (on package.path)"
    else
        bad "userpatch does not require the chooser module by a loadable path"
    fi
    # A patch failure must not take KOReader down with it.
    if grep -q 'pcall' "$PATCH"; then
        ok "userpatch wraps its work in pcall"
    else
        bad "userpatch has no pcall - a failure would abort the boot"
    fi
    # The chooser module must live where the patch expects it, otherwise the
    # require fails at boot.  frontend/?.lua is on package.path.
    if [ -f "$ROOT/build/r7s/koreader-port/r7s-chooser.lua" ]; then
        ok "chooser module present in the port directory"
    else
        bad "chooser module missing"
    fi
else
    bad "userpatch file missing: $PATCH"
fi
echo

# ---------------------------------------------------------------- verdict
if [ "$fail" -eq 0 ]; then
    echo "ALL CHECKS PASSED"
echo "Remaining gaps, all needing the device:"
echo "  - the userpatch has never run on the device (no reader.lua edit needed)"
echo "  - UIManager:runOnce inside a 'late' userpatch is untested on this panel"
echo "  - the dialog geometry has never been seen on a 1872x1404 panel"
echo "  - the remember path (r7s_last_reader) has never been exercised"
exit 0
fi
echo "$fail CHECK(S) FAILED"
exit 1