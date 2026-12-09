# R7s 分区镜像实证：KOReader 入口之谜（2026-10-16）

状态：**已从镜像完全破案**。此前两条推定（"原厂无 KOReader 入口"、"设备 glibc 2.13"）均已用镜像实证替换。

复现方式（macOS，无需设备在线）：

```bash
brew install e2fsprogs
export PATH=/opt/homebrew/opt/e2fsprogs/sbin:$PATH
debugfs -R "cat /opt_orig/script/koreader.sh" artifacts/images/p5_rootfs.bin
```

---

## 一、原厂确实内置了 KOReader 加载器 —— 脚本就在镜像里

`p5_rootfs.bin` 的 `/opt_orig/script/` 下有两个决定性文件（2019-01-09 编译）：

| 文件 | 大小 |
|---|---|
| `koreader.sh` | 2089 B |
| `clear_koreader` | 287 B |

### `koreader.sh` 的完整机制

```sh
isoFile="/user/koreader.img"
mountpoint="/home/mountpoint"
mount ${isoFile} ${mountpoint}        # loop 挂载 KOReader 镜像
export LD_PRELOAD=${mountpoint}"/tcmalloc/libtcmalloc_minimal.so"
export LD_LIBRARY_PATH=${mountpoint}"/common"
export HOME=/user/
cd ${mountpoint}
./luajit -Omaxtrace=100 reader.lua ${ln_file}   # ← 标准 KOReader 入口
```

`clear_koreader` 则负责退出清理：

```sh
pid=`pidof luajit`
kill -9 $pid
umount -l /home/mountpoint/
losetup -d `losetup | grep koreader`   # 卸掉 loop 设备
```

**这就是标准开源 KOReader 的标准目录结构**（`luajit` + `reader.lua` + `tcmalloc/` + `common/`），
不是国文自研的 Qtopia widget。

### ⚠️ 必须区分的一个陷阱

镜像里同时存在 `/opt/image/opt/Qtopia/lib/libeinkkoreader.so`，符号是
`koreader::Koreader::pageUp()`、`koreader::Koreader::loadBook(eink::EBook*)`。

**这是 Qtopia 应用层的一个 widget，与开源 KOReader 只是撞名，无关。**
真正的 KOReader 是上面那个 loop 挂载的 `koreader.img`。

## 二、为什么你看不到入口：`koreader.img` 不在设备上

我把三个分区全查了一遍，`koreader.img` **不存在于任何分区**：

| 分区 | 文件系统 | `/koreader.img` |
|---|---|---|
| `p5_rootfs.bin` | ext4 | ❌ 无 |
| `p9_home.bin`（= `/user`） | ext4 | ❌ `File not found by ext2_lookup` |
| `p10_overlay.bin` | ext4 | ❌ 无 |

**所以"设置里没有 KOReader 入口"是正常的** —— 加载器脚本在，但 payload 镜像没随固件分发。
原厂把这个功能留给厂商按型号投放，国文给 R7s 这一批没放。

（另注：`p8_data.bin` 的 dump 是 ISO9660 会话残留态而非 ext4，属已知的导出瑕疵，
但 `/user` 在 `p9_home`，不影响本结论。）

## 三、glibc 2.13 得到实证（此前是从 libc 命名推定的）

```
/lib/libc-2.13.so    876656 B   9-Jan-2019
/lib/libc.so.6    -> libc-2.13.so
```

`build/check-koreader-glibc.sh` 的 PASS 结论（官方 armhf 包最高需 GLIBC_2.12 ≤ 2.13）**成立**。

## 四、fb/EPD：内核里是国文自研 eink manager，且是全志标准 disp2 框架

`p4_boot6.bin`（Android bootimg，内核 4.9.56）里 `drivers/video/fbdev/sunxi/disp2/` 路径可确认，
并且有国文自己加的 eink 波形控制层：

**波形模式（Kobo 同款命名）**：

```
GC16 / GC16_LOCAL / GLR16 / A2_IN / A2_OUT mode wavefile offset = 0x%08x
```

这组命名与 KOReader `framebuffer_sunxi.lua` 用的
`EINK_GC16_MODE` / `EINK_GLR16_MODE` / `EINK_A2_MODE` **完全对应**。

**关键符号与接口**：

| 证据 | 含义 |
|---|---|
| `bsp_disp_eink_update`、`disp_ioctl` | EPD 更新走 **ioctl**，与 `DISP_EINK_UPDATE2` 同机制 |
| `eink_display_one_frame` / `disp_eink_cache_sync` | 单帧刷新 + 缓存同步 |
| `eink_fresh_hz`、`width=%d, height=%d, fresh_hz=%d` | fb 属性可调刷新率 |
| `dispdbg`、`dispdbg_process`、`disp %d, blank%d` | debugfs 接口存在 |
| `__eink_get_waveform_path` / `load waveform file(%s)` | 波形表从文件加载 |
| `eink is suspend(%d), don't update` / `eink has already resume` | 电源管理已实现 |

### 这一发现推翻了上一版的 fb 结论

上一版我写"sunxi 驱动 Kobo-hardcode，R7s 走 generic 兜底，很可能刷新质量差"——**判断偏悲观**。
镜像显示 R7s 的 EINK 就是 `sunxi/disp2` + `bsp_disp_eink_update`，
与 Kobo 的 `DISP_EINK_UPDATE2` 是同一套全志框架，**只是 ioctl 号要实测确认**。

所以 R7s 适配方式从"可能要改驱动"降级为"改 `framebuffer_sunxi.lua` 的 `isKobo()` 判断"，
工作量大幅缩小。

## 五、修正后的结论

| 项 | 上一版（推定） | 本版（镜像实证） |
|---|---|---|
| 原厂有无 KOReader | 疑有，待确认 | ✅ 加载器在镜像里，但 `koreader.img` 未投放 → 你看不到入口是对的 |
| glibc | 2.13（推定） | ✅ `libc-2.13.so` 实证 |
| KOReader 官方包能否跑 | 未知 | ✅ 能（2.12 ≤ 2.13） |
| fb/EPD 适配 | 可能要走 generic，刷新质量存疑 | ✅ 全志 disp2 + 自研波形控制，适配点只是 `isKobo()` 判断 |

**M1 的最优路径因此更清晰了**：不做"部署到 /tmp 再手工启动"，而是**沿用原厂机制** ——
把官方包打成 `koreader.img` 放进 `/user/`，原厂 `koreader.sh` 就能挂载启动。
这样连"怎么启动"都不用自己发明，退出清理也有现成脚本。
