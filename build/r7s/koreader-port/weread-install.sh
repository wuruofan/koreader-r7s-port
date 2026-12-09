#!/bin/sh
# weread-install.sh -- install the WeRead (weread.koplugin) KOReader plugin on
# the R7s, and manage the "start KOReader straight into the WeRead bookshelf"
# switch.
#
# ⚠️ THIS SCRIPT RUNS **ON THE DEVICE** (busybox ash).  The Mac side only
#    fetches and stages the zip; see weread-fetch.sh.
#
# Usage:
#   sh weread-install.sh install [ZIP] [KO_DIR]   install the plugin
#   sh weread-install.sh enable                   turn autostart on
#   sh weread-install.sh disable                  turn autostart off
#   sh weread-install.sh status                   show what is installed
#
# Defaults: ZIP=/tmp/weread.koplugin-v1.6.0.zip  KO_DIR=/user/koreader
#
# Integrity
# ---------
# The SHA-256 below is the digest GitHub publishes for the v1.6.0 release
# asset (it is the value in the release API's "digest" field, and it was
# verified on the Mac before staging).  The device re-checks it before
# unpacking: a truncated download (the device's wget is not always honest
# about exit codes) must never turn into a half-installed plugin.
#
# Idempotent
# ----------
# "install" removes any previous plugins/weread.koplugin first, so re-running
# is a clean reinstall rather than a merge.

set -u

# ---- the pin: prefer the staged file, fall back to the built-in copy ---------
#
# The authoritative pin lives in build/r7s/baselines.tsv.  This script runs on
# the device and cannot read the repo, so the Mac-side weread-fetch.sh writes
# the resolved values next to the zip as `weread.pin` (KEY=VALUE per line).
#
# The constants below are only a **fallback** for the case where the pin file
# did not get staged.  tools/r7s_baseline_check.py verifies that they still
# match the registry, so the two copies cannot drift apart silently.
#
VER="1.6.0"
SHA256="647abca30fe7638d67c5c24e483409acdedaa758194f177863d1385365258d51"
KO_DEFAULT="/user/koreader"
MARKER="/user/r7s_weread_autostart"

# Where to look for the pin file: next to the script, next to the zip, and the
# two directories the deploy flow actually uses.
load_pin() {
    _pin=""
    # ⚠️ **bare `dirname`, no `--`** (2026-12-05 真机实测): this script runs on
    #    the device, where busybox 1.18.3's dirname does **not** accept `--`
    #    (it prints its usage and returns an error).  Same trap already
    #    documented in build/r7s/koreader-launch.sh:44.
    for _d in "${1:-}" "$(dirname "$0")" /tmp/ko-port /tmp; do
        [ -n "$_d" ] || continue
        [ -f "$_d/weread.pin" ] || continue
        _pin="$_d/weread.pin"
        break
    done
    [ -n "$_pin" ] || return 1
    # Only accept well-formed lines; ignore anything else in the file.
    _v="$(sed -n 's/^VER=\([^ ]*\)$/\1/p' "$_pin" | head -1)"
    _s="$(sed -n 's/^SHA256=\([0-9a-f]\{64\}\)$/\1/p' "$_pin" | head -1)"
    [ -n "$_v" ] && [ -n "$_s" ] || return 1
    VER="$_v"
    SHA256="$_s"
    return 0
}

log() { echo "[weread] $*"; }
die() { echo "[weread] error: $*" >&2; exit 1; }

cmd_install() {
    ko="${2:-$KO_DEFAULT}"
    plugdir="$ko/plugins/weread.koplugin"

    # ⚠️ The pin must be loaded **before** the default zip path is computed:
    #    the default embeds the version, so a staged pin naming a different
    #    version has to be in effect first, or the default would point at the
    #    fallback version's file and miss the staged zip entirely.
    #
    # Look for the pin next to the zip first, then next to this script, then
    # in the two directories the deploy flow actually uses.
    _zipdir=""
    [ -n "${1:-}" ] && _zipdir="$(dirname "$1")"
    if load_pin "$_zipdir"; then
        log "using the staged pin (version ${VER})"
    else
        log "no weread.pin found -- using the built-in pin (version ${VER})"
    fi

    zip="${1:-/tmp/weread.koplugin-v${VER}.zip}"

    [ -f "$zip" ] || die "cannot find ${zip} (run weread-fetch.sh on the Mac, then wget it over)"
    [ -d "$ko/plugins" ] || die "$ko/plugins does not exist -- is this the right KOReader tree?"

    if command -v sha256sum >/dev/null 2>&1; then
        got="$(sha256sum "$zip" | cut -d' ' -f1)"
        [ "$got" = "$SHA256" ] || die "SHA-256 mismatch: expected ${SHA256}, got $got"
        log "SHA-256 verified (version ${VER})"
    else
        die "no sha256sum on the device -- refusing to install without a checksum"
    fi

    # Unpack next to the target and move it into place: a half-extracted
    # plugin directory would be picked up by the loader as a broken plugin.
    tmp="/tmp/.weread-install.$$"
    rm -rf "$tmp"
    mkdir -p "$tmp" || die "cannot create $tmp"
    unzip -o -q "$zip" -d "$tmp" || { rm -rf "$tmp"; die "unzip failed"; }

    [ -f "$tmp/weread.koplugin/main.lua" ]  || { rm -rf "$tmp"; die "the archive has no weread.koplugin/main.lua"; }
    [ -f "$tmp/weread.koplugin/_meta.lua" ] || { rm -rf "$tmp"; die "the archive has no weread.koplugin/_meta.lua"; }

    rm -rf "$plugdir"
    mv "$tmp/weread.koplugin" "$plugdir" || { rm -rf "$tmp"; die "cannot move into $plugdir"; }
    rm -rf "$tmp"

    n=$(ls "$plugdir" | wc -l)
    log "installed v$VER -> ${plugdir} (${n} top-level entries)"
}

cmd_enable() {
    : > "$MARKER" || die "cannot write $MARKER"
    log "autostart enabled ($MARKER exists); the next KOReader start opens the WeRead bookshelf."
    log "to make it effective now, restart KOReader (see docs/06-koreader-port/)."
}

cmd_disable() {
    rm -f "$MARKER"
    log "autostart disabled; KOReader is back to its stock behaviour (file manager only)."
}

cmd_status() {
    ko="${1:-$KO_DEFAULT}"
    if [ -d "$ko/plugins/weread.koplugin" ]; then
        log "plugin: installed -> $ko/plugins/weread.koplugin"
        [ -f "$ko/plugins/weread.koplugin/main.lua" ] && log "  main.lua  present" || log "  main.lua  MISSING!"
        [ -f "$ko/plugins/weread.koplugin/_meta.lua" ] && log "  _meta.lua present" || log "  _meta.lua MISSING!"
    else
        log "plugin: not installed"
    fi
    if [ -f "$MARKER" ]; then
        log "autostart: on ($MARKER exists)"
    else
        log "autostart: off"
    fi
    if [ -f "$ko/patches/2-r7s-weread-autostart.lua" ]; then
        log "patch: installed -> $ko/patches/2-r7s-weread-autostart.lua"
    else
        log "patch: not installed (autostart will not work)"
    fi
}

case "${1:-status}" in
    install) shift; cmd_install "$@" ;;
    enable)  cmd_enable ;;
    disable) cmd_disable ;;
    status)  shift; cmd_status "$@" ;;
    *) echo "usage: $0 {install [ZIP] [KO_DIR] | enable | disable | status}" >&2; exit 1 ;;
esac
