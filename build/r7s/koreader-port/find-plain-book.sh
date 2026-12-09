#!/bin/sh
# Find an epub KOReader can actually render, and give it an ASCII name.
#
# Two things make this awkward on the device:
#   * Chinese file names do not survive the trip out of the device shell --
#     the bytes come across as spaces or as nothing at all, so a path that
#     `find` printed cannot be passed to another command. Everything here
#     therefore happens *on* the device, and only ASCII verdicts are printed.
#   * every book on this device is encrypted by the vendor store, and the
#     encryption is not standard: META-INF/encryption.xml is absent, so no
#     reader can tell what the cipher is. The only reliable test is to look
#     at the decompressed bytes of a text item: plaintext starts with '<' or
#     a letter, ciphertext starts with binary noise.
#
# Output: /user/ko_good.epub -- the first book that decompresses to text.
LOG=/user/r7s_bookhunt.log
: >"$LOG"
say() { echo "$*" >>"$LOG"; }

# The store's own sample is worth testing separately, because the user reports
# that it opens in the stock UI.
cp "/user/BaiduNetDisk/"*.epub /user/ko_store_sample.epub 2>>"$LOG"
say "store sample: $(ls -l /user/ko_store_sample.epub 2>&1 | tail -1)"

# Text test: pull one text item and decide whether it is readable.
is_plain() {
    f="$1"
    item=$(unzip -l "$f" 2>/dev/null | awk '/\.xhtml|\.html|\.htm/ {print $4; exit}')
    [ -n "$item" ] || return 1
    head -c 24 "$f" >/dev/null 2>&1
    # dump the first bytes of that item and look for a printable start
    first=$(unzip -p "$f" "$item" 2>/dev/null | head -c 16 | od -An -tx1 | tr -d ' \n')
    [ -n "$first" ] || return 1
    # '<' is 3c, 'd'/'h' 64/68, 'D'/'H' 44/48 -- a tag or a doctype
    case "$first" in
        3c*|64*|68*|44*|48*|ef*|0a*|20*|2a*) return 0 ;;
    esac
    return 1
}

n=0
good=0
for f in $(find /user -maxdepth 5 -type f -name '*.epub' 2>/dev/null); do
    n=$((n + 1))
    [ $n -gt 80 ] && break
    sz=$(ls -l "$f" 2>/dev/null | awk '{print $5}')
    [ -z "$sz" ] && continue
    if is_plain "$f"; then
        say "PLAIN size=$sz idx=$n"
        cp "$f" /user/ko_good.epub 2>/dev/null && {
            good=1
            say "==> copied to /user/ko_good.epub size=$(ls -l /user/ko_good.epub | awk '{print $5}')"
            break
        }
    else
        say "encrypted size=$sz idx=$n"
    fi
done
say "scanned=$n good=$good"
[ $good -eq 1 ] || say "no plain epub found among the first $n"
echo "GOOD=$good" >>/user/r7s_bookhunt.log
echo "DONE"
