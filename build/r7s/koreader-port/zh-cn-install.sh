#!/bin/sh
# zh-cn-install.sh -- DEVICE side: install the Chinese translation and make
# KOReader start in Chinese.
#
# Usage (on the device):  sh /tmp/ko-port/zh-cn-install.sh [STAGE_DIR]
#   STAGE_DIR  default /tmp/ko-port   (where the device pulled koreader.mo)
#
# Preconditions -- all three matter, or the result is silently wrong:
#   1. the catalog is already in the stage dir
#      (Mac side: sh zh-cn-fetch.sh  →  device: wget .../ko-port/koreader.mo)
#   2. **KOReader must not be running** while we write the setting: it
#      rewrites its own settings file on exit, so a value written while it
#      runs is lost again at the next exit.
#   3. the setting lives in <data dir>/settings.reader.lua under the key
#      "language" (reader.lua:34-36 opens that file as G_reader_settings;
#      reader.lua:56 reads the key). With KO_HOME unset the data dir is "."
#      ⇒ the file is /user/koreader/settings.reader.lua -- the DATA DIR ROOT.
#      NOT settings/settings.lua: that directory holds other settings files
#      (gestures.lua, collection.lua, ...), and no settings file there is ever
#      read for "language". Verified on the device 2026-10-28: language=zh_CN
#      sits at /user/koreader/settings.reader.lua:144, and settings/settings.lua
#      does not exist at all.
#
# Why we let KOReader's own module write the setting instead of editing the
# file by hand: that file is a Lua dump, and luasettings keeps the format
# exactly as KOReader expects (and keeps the .old backup it understands).

set -eu

KO="${KO_DIR:-/user/koreader}"
STAGE="${1:-/tmp/ko-port}"
MO="$STAGE/koreader.mo"

[ -f "$MO" ] || { echo "missing $MO -- run zh-cn-fetch.sh on the Mac first" >&2; exit 1; }
[ -x "$KO/luajit" ] || { echo "bad KO dir: $KO" >&2; exit 1; }

echo "==> installing the catalog"
mkdir -p "$KO/l10n/zh_CN"
cp "$MO" "$KO/l10n/zh_CN/koreader.mo"
ls -l "$KO/l10n/zh_CN/koreader.mo"

echo "==> checking that KOReader is stopped (it would overwrite the setting)"
for p in /proc/[0-9]*; do
    [ -r "$p/cmdline" ] || continue
    case "$(tr '\0' ' ' <"$p/cmdline" 2>/dev/null)" in
        *reader.lua*)
            echo "KOReader is still running (pid ${p#/proc/}) -- stop it first" >&2
            exit 2
            ;;
    esac
done

echo "==> writing language=zh_CN"
cd "$KO"
"$KO/luajit" -e '
package.path = "./?.lua;./frontend/?.lua;./frontend/?/init.lua;./ffi/?.lua;" .. package.path
require("ffi/loadlib")
local DataStorage = require("datastorage")
local s = require("luasettings"):open(DataStorage:getDataDir() .. "/settings.reader.lua")
s:saveSetting("language", "zh_CN")
s:flush()
print("language = " .. tostring(s:readSetting("language")) .. "   file = " .. tostring(s.file))
'

echo
echo "done -- start KOReader now, the UI comes up in Chinese:"
echo "  cd $KO && setsid env KO_DONT_GRAB_INPUT=true ./koreader-launch.sh >/tmp/ko.out 2>&1 </dev/null &"
