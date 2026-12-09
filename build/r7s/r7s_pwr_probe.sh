#!/bin/sh
# r7s_pwr_probe.sh -- 1 Hz sampler for the power-supply nodes and the keepawake
# gate. Answers exactly one class of question: "when I pull the cable, does the
# node I decided to trust actually flip, and how long until the gate reacts?"
#
# Why a sampler and not two `cat`s: the interesting interval is the AC_OFF_HOLD
# debounce (20 s) and the gate transition, both of which happen while nobody is
# typing. A point-in-time read cannot distinguish "never went to 0" from "went
# to 0 and came back before I looked".
#
# Usage (on device):  setsid sh /tmp/r7s_pwr_probe.sh [seconds] &
#   default 240 samples at 1 Hz. Log: /tmp/pwr_probe.log, last line END.
#
# Field notes:
#   ac/online   -- a spot-check found this stuck at 0 regardless of the cable,
#                  which is why ext_power() in r7s_net_guard.sh ORs three cues.
#   usb/online  -- what the same spot-check found actually tracking the charger.
#   batt        -- Charging/Discharging/Full, the third cue.
#   gate        -- presence of /tmp/ignorepowerbutton, i.e. "we are holding
#                  the device awake right now".

LOG=/tmp/pwr_probe.log
N=${1:-240}

: >"$LOG"
i=0
while [ "$i" -lt "$N" ]; do
    up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
    ac=$(cat /sys/class/power_supply/ac/online 2>/dev/null)
    usb=$(cat /sys/class/power_supply/usb/online 2>/dev/null)
    st=$(cat /sys/class/power_supply/battery/status 2>/dev/null)
    cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)
    if [ -f /tmp/ignorepowerbutton ]; then gate=1; else gate=0; fi
    echo "$up ac=$ac usb=$usb batt=$st cap=$cap gate=$gate" >>"$LOG"
    i=$((i + 1))
    sleep 1
done
echo "END" >>"$LOG"
