#!/bin/sh
# zh-cn-fetch.sh -- Mac side: build KOReader's Chinese translation
# (koreader.mo) and stage it for the device.
#
# ⚠️ THIS SCRIPT RUNS **ON THE MAC**.  The device side is zh-cn-install.sh.
#
# Usage: sh zh-cn-fetch.sh [STAGE_DIR]
#   STAGE_DIR  default /tmp/ko-port  (the directory served over HTTP to the
#               device; the device pulls <STAGE_DIR>/<basename>)
#
# Why the translation is not in git
# ---------------------------------
# It is an upstream artifact (github.com/koreader/koreader-translations, a
# submodule of koreader/koreader) and the compiled catalog is a ~450 KB
# binary that changes whenever upstream retranslates.  Same policy as the
# WeRead plugin zip: keep the recipe, not the artifact.
#
# Why it has to be compiled at all
# --------------------------------
# KOReader's gettext reads **compiled** message catalogs:
#     frontend/gettext.lua:35-36    dirname = "l10n", textdomain = "koreader"
#     frontend/gettext.lua:177      local mo = GetText.dirname .. "/" .. new_lang
#                                              .. "/" .. GetText.textdomain .. ".mo"
# The Kindle package we deployed ships l10n/ for ~60 languages, but its
# l10n/zh_CN/ directory is EMPTY (device fact, checked 2026-10-28; an earlier
# note claiming the package has no l10n/ at all was wrong), so a zh_CN
# session silently falls back to English until this file is put in place --
# setting the "language" preference alone changes nothing.
#
# The language value is the directory name: reader.lua:56 does
#     local lang_locale = G_reader_settings:readSetting("language")
# and gettext.lua:177 turns it into "l10n/<value>/koreader.mo" ⇒ "zh_CN".

set -eu

STAGE="${1:-/tmp/ko-port}"
PO_URL="https://raw.githubusercontent.com/koreader/koreader-translations/master/zh_CN/koreader.po"

command -v msgfmt >/dev/null 2>&1 || {
    echo "need gettext's msgfmt -- brew install gettext" >&2
    exit 1
}

mkdir -p "$STAGE"
cd "$STAGE"

echo "==> fetching $PO_URL"
curl -fsSL -o zh_CN.po "$PO_URL"

echo "==> compiling"
msgfmt -o koreader.mo zh_CN.po

ls -l zh_CN.po koreader.mo

echo "==> sanity check (expect 设置 below)"
msgunfmt koreader.mo | grep -m1 -A1 '^msgid "Settings"' || true

echo
echo "staged: $STAGE/koreader.mo"
echo "device: /user/koreader/l10n/zh_CN/koreader.mo   (zh-cn-install.sh does it)"
