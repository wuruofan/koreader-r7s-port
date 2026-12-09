#!/bin/sh
# 打包 R7s 用的 KOReader 部署产物（离线执行，不需要设备）
#
# 产物：build/r7s/dist/koreader/     —— 推到设备 /user/koreader/（**不是 /opt/koreader**）
#
# ⚠️ 2026-11-04 订正三件事（都是真 bug，不是洁癖）：
#
#   ① **ABI 打错了**。本脚本过去打的是 `build/probe/kobo`（**armhf 硬浮点**），
#      而设备是 **armel 软浮点** ⇒ 装上去「浮点全错且不崩」。
#      「选 kindle 而不是 kobo」的**唯一原因**就是这条，打包链却还停在 kobo 上。
#      现在只认 **kindle 官方包**，且 `check-koreader-glibc.sh` 会用 `file` 判
#      ELF 解释器，armhf 直接 FAIL。
#   ② **安装路径错了**。产物注释与旧 `deploy.sh` 都写 `/opt/koreader`，
#      而 KOReader 实际在 **`/user/koreader`**（apply.sh 的默认值就是它）。
#   ③ **不再装 `chooser.sh`**。它是 fbink 版的旧选择器，前提不成立（fb0 写不进），
#      已归档到 `build/r7s/archive/`。
#
# 关键裁剪：官方包 42MB，含大量设备专属文件（nickel.sh/scp/tar/sftp-server/
# wifi 脚本/Kobo 字体等）。R7s 用不到，删掉能省一半体积和一堆报错。

set -eu

KO_VERSION="${KO_VERSION:-2026.07.1}"
SRC_ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)"
PROBE_DIR="$SRC_ROOT/probe/kindle"
DIST="$SRC_ROOT/r7s/dist"
SRC="$SRC_ROOT/r7s/koreader-launch.sh"
ZIP="$SRC_ROOT/probe/koreader-kindle-v${KO_VERSION}.zip"
URL="https://github.com/koreader/koreader/releases/download/v${KO_VERSION}/koreader-kindle-v${KO_VERSION}.zip"
# 官方 release 给的 sha256（GitHub API assets[].digest）—— 下载坏了要**报错**，
# 不能悄悄产出一个半截的 KOReader 树。
SHA256_EXPECTED="${SHA256_EXPECTED:-1fa9cc2784ffa42eaa309445d4e81661f825614c9c32349554fed6e4c8757a1d}"

# ---------------------------------------------------------------- 0. 取官方包
if [ ! -d "$PROBE_DIR/koreader" ]; then
    if [ ! -f "$ZIP" ]; then
        echo "==> 下载 kindle 官方包（${KO_VERSION}，约 41MB）"
        mkdir -p "$SRC_ROOT/probe"
        curl -fL --http1.1 --retry 3 --retry-all-errors --retry-delay 2 \
             --connect-timeout 15 --max-time 600 \
             -o "$ZIP" "$URL" || { echo "下载失败: $URL" >&2; exit 1; }
    fi
    echo "==> 校验 sha256"
    GOT=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
    if [ "$GOT" != "$SHA256_EXPECTED" ]; then
        echo "sha256 不符（下载损坏或被替换）" >&2
        echo "  期望: $SHA256_EXPECTED" >&2
        echo "  实际: $GOT" >&2
        echo "  → 删掉 $ZIP 重下" >&2
        # ⚠️ **下载可能被截断**（2026-12-07 实测）：拿到的只有 28.6 MB，
        #    官方资产是 40.7 MB ⇒ 摘要自然对不上。curl 的退出码可能是 0
        #    （连接被对端悄悄掐断），所以**光看退出码不够**，必须查大小与摘要。
        #    ⇒ 自动删掉坏文件并重下一次，别让用户自己手动删。
        SZ=$(wc -c < "$ZIP" | tr -d ' ')
        echo "  大小: $SZ 字节" >&2
        rm -f "$ZIP"
        echo "  → 已删掉坏文件，重下一次" >&2
        mkdir -p "$SRC_ROOT/probe"
        curl -fL --http1.1 --retry 3 --retry-all-errors --retry-delay 2 \
             --connect-timeout 15 --max-time 600 \
             -o "$ZIP" "$URL" || { echo "下载失败: $URL" >&2; exit 1; }
        GOT=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
        if [ "$GOT" != "$SHA256_EXPECTED" ]; then
            echo "重下后 sha256 仍不符，放弃（上游资产可能被替换）" >&2
            echo "  期望: $SHA256_EXPECTED" >&2
            echo "  实际: $GOT" >&2
            exit 1
        fi
    fi
    echo "==> 解压"
    mkdir -p "$PROBE_DIR"
    unzip -q -o "$ZIP" -d "$PROBE_DIR"
fi

# ---------------------------------------------------------------- 1. ABI 校验
echo "==> ABI 校验（glibc 符号版本 + 浮点 ABI）"
# 闸门 ②（浮点）才是决定性的：armhf 包能轻松骗过 glibc 检查
"$SRC_ROOT/check-koreader-glibc.sh" "$PROBE_DIR/koreader" >/dev/null || {
    echo "ABI 不兼容（glibc 或浮点），中止打包" >&2
    exit 1
}

# ---------------------------------------------------------------- 2. 组装
#
# ⚠️ **在临时目录里组装，成功后再换入**（2026-12-07 修）。
# 旧写法是 `rm -rf "$DIST"` 然后直接复制 —— 于是一次失败（下载被截断、
# ABI 校验不过、磁盘满）就会把**上一份好的树**删掉、新的又没组装出来，
# 装机脚本于是什么都没有可装。实测就是这么丢掉了 build/r7s/dist/koreader。
#
# ⇒ 现在：STAGE 组装 → 校验产物完整 → 才换进 $DIST。
STAGE="$DIST.staging"
rm -rf "$STAGE"
mkdir -p "$STAGE"
echo "==> 复制核心文件 ($KO_VERSION)"
cp -R "$PROBE_DIR/koreader" "$STAGE/koreader"

cd "$STAGE/koreader"

# 删除设备专属/无用文件。保留 luajit reader.lua libs ffi frontend plugins data 等。
echo "==> 裁剪设备专属文件"
rm -f  nickel.sh sdcv dbclient dropbear scp sftp-server tar zsync2 \
       spinning_zsync obtain-ip.sh enable-wifi.sh disable-wifi.sh release-ip.sh \
       restore-wifi-async.sh update_once.marker \
       koreader.png 2>/dev/null || true
# kindle 包自带 frontend/device/kindle/（powerd.lua / event_map_kindle4.lua /
# mockrtc.lua）—— **留着**，端口要跟它共存；但 kobo 目录要清掉，
# 免得 isKobo() 误判（fb_sunxi.lua 的设备类型闸门会看它）。
rm -rf frontend/device/kobo 2>/dev/null || true

# 字体瘦身：官方包带 3 套，R7s 只需 1 套 + 中文
echo "==> 精简字体"
if [ -d fonts/droid ]; then mv fonts/droid fonts/keep-droid 2>/dev/null || true; fi
rm -rf fonts/freefont fonts/urw 2>/dev/null || true
[ -d fonts/keep-droid ] && mv fonts/keep-droid fonts/droid

cp "$SRC"    ./koreader-launch.sh
chmod +x koreader-launch.sh luajit fbink fbdepth 2>/dev/null || true

# ---- 产物自检：缺了关键文件就别换入 ------------------------------------
for _need in luajit reader.lua frontend ffi libs; do
    [ -e "$STAGE/koreader/$_need" ] || {
        echo "组装产物缺 $_need，放弃（不覆盖上一份好的树）" >&2
        rm -rf "$STAGE"
        exit 1
    }
done

# ---- 换入：先移走旧的，成功后删 ----------------------------------------
echo "==> 换入 $DIST"
rm -rf "$DIST.old"
[ -d "$DIST" ] && mv "$DIST" "$DIST.old"
mv "$STAGE" "$DIST"
rm -rf "$DIST.old"

cd "$DIST/koreader"

echo "==> 统计"
du -sh . 2>/dev/null || true
echo "文件数: $(find . -type f | wc -l | tr -d ' ')"
echo
echo "产物就位: $DIST/koreader/"
echo "装机目标: /user/koreader/   ← 不是 /opt/koreader（旧 deploy.sh 的路径是错的）"
echo "端口/补丁: 另推 build/r7s/koreader-port/ 到设备 /tmp/ko-port/，跑 apply.sh"
echo "完整清单: build/r7s/manifest.tsv"
