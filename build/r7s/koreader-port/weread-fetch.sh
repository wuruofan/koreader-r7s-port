#!/bin/sh
# weread-fetch.sh -- Mac side: fetch the WeRead KOReader plugin release and
# verify it, so it can be staged for the device.
#
# ⚠️ THIS SCRIPT RUNS **ON THE MAC**.  The device side is weread-install.sh.
#
# Usage: sh weread-fetch.sh [STAGE_DIR]
#   STAGE_DIR  default /tmp/ko-port  (the directory served over HTTP to the
#               device; the device pulls <STAGE_DIR>/<basename>)
#
# Why the plugin is not in git
# ----------------------------
# It is a third-party release artifact (like dist/ or the official KOReader
# packages): ~910 KB of upstream code that changes on its own schedule.
# The repo keeps the installer, the pinned version and the pinned digest
# instead, so the install is reproducible and verifiable but nothing bloats.
#
# Source: github.com/finlater/weread.koplugin (the upstream project).
# The digest below is the one GitHub publishes for the release asset and it
# was verified locally against the downloaded file.

set -eu

# ---- the pin lives in ONE place: build/r7s/baselines.tsv ------------------------
#
# This script used to carry its own copy of the version and the digest, and
# so did weread-install.sh -- two copies of the same fact, which drift the
# moment one of them is edited.  The registry is now the single source of
# truth; this script reads it.
#
# The device-side installer cannot read the repo (it runs on the R7s), so we
# also write the resolved pin next to the staged zip as `weread.pin`.  The
# installer prefers that file and falls back to its own constant, and
# tools/r7s_baseline_check.py verifies that the constant still matches the
# registry.
#
# Pin file format: KEY=VALUE, one per line.
#
BASELINES="${BASELINES:-$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)/baselines.tsv}"
PIN_NAME="weread-upstream"

die() { echo "[weread-fetch] 错误: $*" >&2; exit 1; }

[ -f "$BASELINES" ] || die "找不到基线登记表: $BASELINES"

# Read the pin out of the TSV (skip comments and the header row).
#
# ⚠️ The awk here must run on **both** macOS (BSD awk) and the device's busybox
#    awk.  Neither supports `$col["name"]` (an array element as a field
#    subscript) -- BSD awk rejects it outright, and POSIX awk does not require
#    it.  So the column numbers are resolved once from the header into plain
#    variables, and the fields are then read by number.
eval "$(awk -F'\t' -v want="$PIN_NAME" '
    /^[[:space:]]*#/ { next }
    $0 == "" { next }
    !seen_header {
        for (i = 1; i <= NF; i++) {
            if ($i == "线名")         c_name = i
            else if ($i == "基线标识") c_ver  = i
            else if ($i == "制品SHA256") c_sha = i
            else if ($i == "上游仓库") c_repo = i
            else if ($i == "制品")     c_asset = i
        }
        seen_header = 1
        next
    }
    {
        if (c_name == 0 || $c_name != want) next
        if (c_ver)   printf "VER=%s\n",    $c_ver
        if (c_sha)   printf "SHA256=%s\n", $c_sha
        if (c_repo)  printf "REPO=%s\n",   $c_repo
        if (c_asset) printf "ASSET=%s\n",  $c_asset
        found = 1
        exit
    }
    END { if (!found) exit 3 }
' "$BASELINES")" || die "登记表里没有 $PIN_NAME 这一行: $BASELINES"

[ -n "${VER:-}" ] && [ -n "${SHA256:-}" ] && [ -n "${REPO:-}" ] \
    || die "$PIN_NAME 那行缺字段（基线标识/制品SHA256/上游仓库）"

VER="${VER#v}"                 # the registry writes v1.6.0, the URL needs 1.6.0
ASSET="${ASSET:-weread.koplugin-v${VER}.zip}"
URL="https://github.com/${REPO}/releases/download/v${VER}/${ASSET}"

STAGE="${1:-/tmp/ko-port}"
mkdir -p "$STAGE"
OUT="$STAGE/$ASSET"

log() { echo "[weread-fetch] $*"; }

if [ -f "$OUT" ]; then
    got="$(shasum -a 256 "$OUT" | cut -d' ' -f1)"
    if [ "$got" = "$SHA256" ]; then
        log "已存在且校验通过，跳过下载: $OUT"
        # Still write the pin -- the installer needs it even when the zip was
        # staged by an earlier run.
        printf 'VER=%s\nSHA256=%s\nREPO=%s\nASSET=%s\n' \
            "$VER" "$SHA256" "$REPO" "$ASSET" > "$STAGE/weread.pin"
        exit 0
    fi
    log "已存在的文件校验不符，重新下载"
    rm -f "$OUT"
fi

log "下载 $URL"
#
# ⚠️ **Two curl flags matter here** (real install on the device,
# 2026-12-07):
#
#   * `--http1.1` -- GitHub's HTTP/2 on this network dies with
#     "curl: (16) Error in the HTTP2 framing layer" after ~90 s of
#     zero progress.  HTTP/1.1 does not hit that bug.
#   * `--retry-all-errors` -- plain `--retry` only retries HTTP status
#     errors, not transport errors like the one above.
#
# And the download goes to a **.part** file that is only moved into place
# after the SHA-256 matches, so a failed attempt never leaves a truncated
# zip behind for the next run to "reuse".
TMP="$OUT.part"
ok=0
attempt=0
while [ "$attempt" -lt 3 ]; do
    attempt=$((attempt + 1))
    rm -f "$TMP"
    # ⚠️ **The timeouts matter**: without --connect-timeout/--max-time a
    #   stalled GitHub connection hangs the installer for minutes with
    #   zero progress (measured 2026-12-07: 9 minutes and counting).
    if curl -fL --http1.1 --retry 3 --retry-all-errors --retry-delay 2 \
            --connect-timeout 15 --max-time 120 \
            -o "$TMP" "$URL"; then
        got="$(shasum -a 256 "$TMP" | cut -d' ' -f1)"
        if [ "$got" = "$SHA256" ]; then
            mv -f "$TMP" "$OUT"
            ok=1
            break
        fi
        log "SHA-256 不符（期望 ${SHA256}，实际 $got）-> 删掉重下"
    fi
    rm -f "$TMP"
    if [ "$attempt" -lt 3 ]; then
        log "第 ${attempt} 次下载失败，重试"
    fi
done
[ "$ok" = 1 ] || die "下载失败（试了 3 次）"

log "SHA-256 校验通过 (v$VER)"
log "staged: $OUT"

# Write the resolved pin next to the zip so the device-side installer can
# verify against the same values without carrying its own copy.
#
# ⚠️ Written **every** run, not only on a fresh download: the pin is what the
#    installer trusts, so it must reflect the registry even when the zip was
#    already staged (e.g. the registry moved and the zip happens to match).
cat > "$STAGE/weread.pin" <<EOF
VER=$VER
SHA256=$SHA256
REPO=$REPO
ASSET=$ASSET
EOF
log "pin: $STAGE/weread.pin"

# Sanity: the loader requires <name>.koplugin/ with main.lua + _meta.lua.
unzip -l "$OUT" | grep -q "weread.koplugin/main.lua"  || die "包里没有 weread.koplugin/main.lua"
unzip -l "$OUT" | grep -q "weread.koplugin/_meta.lua" || die "包里没有 weread.koplugin/_meta.lua"
log "包结构检查通过"
