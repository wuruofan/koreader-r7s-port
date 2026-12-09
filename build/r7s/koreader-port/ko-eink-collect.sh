#!/bin/sh
# Collect eink driver log lines into $LOG, once per second.
#
# Two reasons this is a poller and not `dmesg | tail`:
#   1) the ring buffer here is flooded by `sunxi-mmc sdc1 ... cmd 52 RTO`
#      every few seconds (empty/ailing SD slot) and wraps in ~75 s, so a slow
#      read loses the very frame we care about;
#   2) before a hang the driver prints "Has image to be processed" hundreds of
#      times, and keeping earlier output makes the boundary unreadable.
# `dmesg -c` drains the increment, which also keeps the mmc noise out of the way.
# Only eink-related lines are appended: submitting mode=, the all_dec_frame
# completion, and the wait-loop marker.
LOG=/user/ko_eink.log
DUR=${1:-180}
: > "$LOG"
i=0
while [ "$i" -lt "$DUR" ]; do
    dmesg -c 2>/dev/null | grep -E "new update|mode=0x|Has image|all_dec|eink|DISP_EINK" >> "$LOG"
    i=$((i + 1))
    sleep 1
done
echo "collector done after ${DUR}s" >> "$LOG"
