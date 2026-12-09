# R7s 部署方案：启动选择器 + 定制引导（2026-10-16）

状态：**离线产物已全部就绪**，等设备联网即可部署验证。

> ⚠️ **历史文档（2026-10-16 的方案快照，勿照着执行）**
> 本文的 `chooser.sh` / `deploy.sh` 路线**已被作废**，两个脚本现在在
> `build/r7s/archive/`：fbink 画界面的前提不成立（fb0 写不进，见
> `docs/reviews/2026-10-19-fb0-display-path-retest.md`），选择器改成
> 「KOReader 的 ion/disp 后端 + 一次 UPDATE2」（`build/r7s/koreader-port/r7s-chooser.lua`）。
> `deploy.sh` 自己还带着三条已被否决的写法（直接 `cat > /opt/script/startqpe`、
> 回退用 `rm -f` 造 whiteout、备份放 `/opt`）⇒ **当遗留物归档，不是装机入口**。
> 当前装机入口见 `build/r7s/README.md`。

---

## 一、方案总览

```
开机 → rcS → /opt/script/startqpe（我们劫持点）
                    ↓
              chooser.sh  ── fbink 画选择界面
                    ↓ 读 /dev/input/event*
        ┌───────────┴───────────┐
     上半屏                  下半屏
        ↓                      ↓
   KOReader               原厂 startqpe.factory
koreader-launch.sh       （= 原厂 startqpe_guowen_v6）
        ↓
  ./luajit reader.lua（无参数 → 直接进书架）
```

**为什么这个方案成立**（全部来自镜像实证，非推测）：

| 事实 | 出处 |
|---|---|
| `/etc/inittab` 走 `rcS` → `/opt/script/startqpe` | `cat /etc/inittab`、`rcS` 尾部 |
| `rcS` 优先用 `/opt/script`，不存在才用 `/opt_orig/script` | `SCRIPT_DIR=` 三行判断 |
| `startqpe` 是软链 → `startqpe_guowen_v6` | `debugfs stat` → `Fast link dest` |
| 原厂在**后台**跑 `qpeentry &`，不阻塞 rcS | `startqpe_guowen_v6:218-222` |
| 内核是全志 `sunxi/disp2` + eink 波形（GC16/GLR16/A2） | `p4_boot6.bin` 符号与字符串 |

**关键红利**：因为原厂 `qpeentry` 是后台启动，劫持 `startqpe` 不会卡住开机流程，
也不存在和 Qtopia 抢 fb 的时序问题 —— chooser 独占 fb，退出后原厂再起。

## 二、定制引导脚本（相对原厂改了三处）

原厂 `/opt/script/koreader.sh` 直接跑最新 KOReader 会挂，三处必须改：

| 原厂 | 问题 | 改法 |
|---|---|---|
| `mount /user/koreader.img` | 镜像不存在，且新版 KOReader 不分发 img | 原地运行，不挂载 |
| `export LD_PRELOAD=.../tcmalloc/libtcmalloc_minimal.so` | 新版无 `tcmalloc/` 目录（实测缺失） | 删除该行 |
| `if [ !-f "$*" ]; then doExit; fi` | 无参数直接退出，进不去书架 | 沿用官方 `./reader.lua "$@"` |

第三处的依据：官方 `koreader.sh:435` 就是 `./reader.lua "$@"`，
`reader.lua:252-301` 确认无参数分支走 `FileManager:showFiles(home_dir)`。

保留的官方逻辑：cpufreq governor 切 interactive、HOME 隔离到 `/user`。

## 三、文件清单

```
build/r7s/
├── koreader-launch.sh   # 定制引导（替代原厂 koreader.sh）
├── archive/chooser.sh   # 启动选择器（fbink 版）—— 已作废，见文首
├── archive/deploy.sh    # 设备侧安装（分两阶段）—— 已作废，见文首
├── make-dist.sh         # 离线打包（已执行，产物 81MB/1008 文件）
└── dist/koreader/       # 产物：直接放设备 /opt/koreader/
```

`make-dist.sh` 做的裁剪（42MB → 81MB 是因为原包含大量 Kobo 资产被删后重新统计）：

- 删 `nickel.sh` / `scp` / `sftp-server` / `tar` / `dropbear` / wifi 脚本
- 删 `frontend/device/kobo/` —— **必须删**，否则 `isKobo()` 可能误判
- 保留 `frontend/device/generic/` —— R7s 走这条
- 字体只留 droid 一套

## 四、部署步骤（设备联网后）

### 关于 IP

设备走 DHCP，IP 每次可能变，但**开启「WiFi 传输」时屏幕会直接显示当前 IP**，
照着填即可，不需要扫描或发现流程。

### 阶段 1：只装不自启（先验证，别跳这步）

```bash
# Mac 上：打包并起 HTTP 服务（IP 用本机当前地址）
cd build
./r7s/make-dist.sh
cd r7s/dist && tar czf koreader.tgz koreader && python3 -m http.server 8000
```

在设备上执行（`<本机IP>` 用 `ipconfig getifaddr en0` 查）：

```sh
cd /tmp
wget http://<本机IP>:8000/koreader.tgz
tar xzf koreader.tgz
sh archive/deploy.sh         # 复制到 /opt/koreader 后停住（作废路径，见文首）

/opt/koreader/koreader-launch.sh    # ← 手动启动，验证 UI + 翻页
```

走反向拉取（设备 wget）而非 Mac 推送：只需设备知道 Mac 的地址。

### 为什么用 WiFi 而不是 USB（选型结论）

详见 `2026-10-16-usb-mode-investigation.md`，一句话版：

- USB 当网卡 / 起 shell → 内核**没编译** RNDIS/ECM/ADB/Serial，否决
- USB mass_storage → 内核有，但会遮蔽 `/opt` 所在分区，否决
- USB MTP（现状）→ 根是 `/user`，够不着 `/opt`，且 macOS 不原生支持，不投入
- **WiFi** → 设备屏显 IP + busybox `wget`/`tar`，HTTP/FTP 均已验证 ✅

**这一步要确认**：UI 出画面、翻页正常、波形无残影。
如果失败就是 fb ioctl 不匹配（唯一预期风险），日志在 `crash.log`。

### 阶段 2：启用开机选择器

```bash
# 设备上（阶段 1 验证通过后）
SKIP_SELFTEST=1 sh archive/deploy.sh
```

这会写 `/opt/script/startqpe` → `chooser.sh`，并备份原厂到
`/opt/script/startqpe.factory`。

### 回退

```bash
rm -f /opt/script/startqpe          # 删掉即回退原厂
rm -rf /opt/koreader               # 如需彻底卸载
```

**全程不写系统分区**：`/etc/inittab`、`/opt_orig`、rootfs 都不动。

## 五、chooser 的实现取舍

> ⛔ **2026-10-19 否决：本节"用 fbink 画界面"的前提不成立。**
> fbink 直写 `/dev/fb0`，而 fb0 的像素区不是面板内容来源（Qtopia 显示中 fb0 全零，
> 厂商进程开着它却不写，像素走 `/dev/disp` 图层）。证据：
> `docs/reviews/2026-10-19-fb0-display-path-retest.md`。
> 替代路线（按成本排）：① 用 `/user/koreader/luajit` 加载 `framebuffer_ion` 画一张
> 再发 `DISP_EINK_UPDATE2`；② 找厂商"显示一张 bmp"的入口（关机画面 `close.bmp`
> 就是这么画的）。下面这一节的实现细节保留，但"fbink / 直写 fb0"两条要按此改写
> 后再实施。

用 `fbink` 画界面而非自己写 fb：

- `fbink` 是 KOReader 自带，已内含 `wakeup_epdc_kobo_sunxi`（全志 EPD 唤醒路径）
- 直接操作 `/dev/fb0`，支持 `--waveform GC16`（与内核的 GC16 波形对应）
- 不需要编译任何 C 代码 —— 设备上只有 busybox

读触控用 `od` 解析 evdev（armv7 下 `struct input_event` = 8B timeval + 2B type + 2B code + 4B value）：

- EV_ABS(3) / ABS_Y(0x35) → 记录 Y
- EV_KEY(1) / BTN_TOUCH(0x14a) 或 KEY_ENTER(28) value=1 → 判定点击
- Y < 屏高一半 → KOReader，否则原厂

**已知局限**：`od` 每次读 16 字节可能跨事件边界，极端情况下会漏事件。
首次上机若发现点不动，改用 `fbink --interactive` 或写个小 C 读事件更稳。

## 六、待实测风险

| 风险 | 概率 | 症状 | 对策 |
|---|---|---|---|
| sunxi ioctl 号与 Kobo 不一致 | 中 | 白屏 / 无刷新 | 改 `framebuffer_sunxi.lua` 的 `isKobo()` 分支 |
| fbink 的 Kobo 专用路径在 R7s 上不工作 | 中 | 选择界面画不出 | 改用 `fbdepth` 或极简 framebuffer 直写 |
| ABS_Y 量程不是 0~1872 | 低 | 点击区域错位 | `hexdump -C /dev/input/event0` 触屏取值，按实测量程调 `SCREEN_H` |
| GC16 波形不被设备固件接受 | 低 | 刷新异常/花屏 | 去掉 `--waveform GC16` 用默认 AUTO |

## 七、两个已修正的实现错误（记录以免重犯）

**① `fbink --row/--col` 单位是字符行/列，不是像素。**
最初按像素算位置（`--row 468`），实际含义是"第 468 个字符行"，会把文字甩到屏幕外。
正确用法：`--row` 取小值（几十），或用负值从屏幕底部往回数 —— 后者正好适合把下半区选项放到屏幕下部。

**② evdev 的 ABS_Y 原点在屏幕左下角。**
Linux 输入坐标系 Y 向上，而 fbink 绘制 Y 向下。
最初按"Y 小 = 上半屏"判定，实际相反，改为 `Y > 屏高一半 → 上半屏`。

## 八、设备自检命令（部署时先跑）

```sh
cat /sys/class/graphics/fb0/virtual_size      # 预期 1404,1872
cat /sys/class/graphics/fb0/name              # fb 驱动名
cat /sys/kernel/debug/dispdbg/name 2>&1      # EPD debugfs 是否可用
hexdump -C /dev/input/event0 | head -20       # 触屏，看 ABS_X/ABS_Y 量程与原点
ls /dev/input/event*                          # 触控设备节点
```
