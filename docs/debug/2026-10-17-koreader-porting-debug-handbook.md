# KOReader 移植调试手册（2026-10-17）

> 本文记录 R7s 上把 KOReader 跑通的全过程与**可复用的调试方法**。
> 接手入口见 `docs/handoff/2026-10-17-koreader-port-first-run.md`（个人工作日志，**不发布**）。
> 设备事实的权威来源是 `/user` 下实测，**任何与本文冲突的结论以实测为准**。

---

## 1. 调试通道（最重要，先看这节）

设备上没有 SSH。**四条通道，全部实测过**（2026-10-17，见 §1.5 选型表）：

| # | 通道 | 方向 | 状态 |
|---|---|---|---|
| 1.1 | telnet 后门 2323 | 双向（命令 + 小文件） | 常驻主力 |
| 1.2 | HTTP + `wget` | Mac → 设备（大文件） | 主力 |
| 1.3 | telnet hex 回传 | 设备 → Mac（gzip 后小文件） | 主力 |
| 1.4 | 原厂 `pure-ftpd` | 双向 | 可用但有坑，见下 |

### 1.1 telnet 后门（主力）

`telnetd -F -l /bin/sh -p 2323` 开机自启（由 `/opt/script/startqpe` wrapper 拉起）。给 root shell。

```bash
# Mac 侧：一条命令灌进设备（关键技巧，务必掌握）
(printf 'cmd1\ncmd2\n'; sleep 6) | LC_ALL=C nc -w 12 192.168.1.8 2323 | LC_ALL=C tr -cd '\11\12\15\40-\377'
```

三个细节，缺一个就拿不到干净输出：

| 技巧 | 原因 |
|---|---|
| `sleep N` 保持 stdin 打开 | nc 一发完就关，设备 shell 会被打断 |
| `LC_ALL=C tr -cd '\11\12\15\40-\377'` | telnet 会话混入 IAC 协商字节与 ANSI 转义，不滤掉输出全是乱码 |
| `LC_ALL=C` | 否则 macOS `tr` 报 `Illegal byte sequence` |

两个**实测踩过的转义坑**（telnet 里没有本地 shell 帮你解转义）：

- **`%s` / `%d` 等必须写 `%%s`**：`date +%s` 在设备上会变成 `date +`（`printf` 在你这一侧就把 `%s` 吃掉了，设备收到的是残缺命令）。想传 `date +%s` 就写 `date +%%s`
- **`$` 要转义**：设备上的 `$(...)` 会被 Mac 侧 shell 先展开。要原样送达必须写 `\$(...)` 或改用单引号包裹

实测往返延迟：一条命令 `echo` 约 **3.4 s**（其中绝大部分是我模板里的 `sleep`），所以**批量合并命令**比追求单条速度更划算。

### 1.2 HTTP（Mac→设备传文件）

Mac 起服务，设备 `wget` 拉：

```bash
cd /tmp && python3 -m http.server 8123     # cwd 决定 URL 路径
# 设备侧（必须 setsid 脱离会话，否则会话关闭时 wget 被 SIGHUP 杀掉）
cd /tmp/ko-port && setsid wget -q -O xxx.lua http://192.168.1.153:8123/ko-port/xxx.lua
```

**实测：8 MB / 7 s ≈ 1.17 MB/s，MD5 完全一致。** 这是唯一可靠的设备下载通道。

> `-q` 会把错误也吞掉（静默失败、文件不生成）。**调试阶段不要用 `-q`**，去掉它才有 `Connecting to ...` 和进度条。本次就因为 `-q` 白跑了一轮。
> URL 路径相对 Mac 侧的 http.server cwd，不是相对设备 cwd —— 这两个 cwd 无关，最容易搞错。

### 1.3 反向取文件（设备→Mac）：只能靠文本通道

设备没有 `nc`、没有 `httpd`，唯一出口是 §1.1 的 telnet 文本通道。**只能传小文件**：

```bash
# 设备：hex 编码后打印
od -An -v -tx1 /tmp/x.gz | tr -d ' \n'; echo
# Mac：取最长连续 hex 串还原
python3 -c "
import re,hashlib
t=open('/tmp/hex.txt','rb').read().decode('ascii','ignore')
runs=sorted(re.findall(r'[0-9a-fA-F]{500,}',t),key=len,reverse=True)
h=runs[0]; h=h[:-1] if len(h)%2 else h
d=bytes.fromhex(h); print(len(d),hashlib.md5(d).hexdigest()); open('/tmp/x','wb').write(d)"
```

**必须 md5 校验**：hex 传输会被静默截断。先在设备端 `md5sum` 记下期望值。

> 容量上限实测约 **15 MB 的 hex 字符**（≈7 MB 二进制）。但墨水屏图像 gzip 后只有 10–20 KB，这个通道对"dump 一张屏"完全够用。

### 1.4 原厂 FTP：`pure-ftpd`（可用，但别当主力）

**先纠正一个认知**：原厂 FTP **不依赖** WiFi 传书/传书 UI。它是 `/opt/script/start_ftpd.sh` 拉起的独立进程，与传书（nginx + Qtopia 应用）是**两套东西**：

| | 原厂 FTP | 原厂「WiFi 传书」 |
|---|---|---|
| 服务 | `/bin/pure-ftpd`（`/opt/image/.../pure-ftpd`） | nginx (`/opt/image/opt/Qtopia/nginx/sbin/nginx`) |
| 脚本 | `start_ftpd.sh` / `stop_ftpd.sh` | `startfileserver.sh` / `stopfileserver.sh` |
| 依赖 Qtopia UI | ❌ 不依赖 | ✅ 依赖 |

实测特性：

- 手动 `/opt/script/start_ftpd.sh` 即可拉起，监听 **21**；`stop_ftpd.sh` 是 `killall -9 pure-ftpd`
- **匿名登录可用**（`230 Anonymous user logged in`），无需账号
- **FTP 根目录 = `/user`**（所以 `ftp://host/tmp/x` 会报 `550 No such file`，`/tmp` 在 FTP 里根本不存在）
- **被动模式被禁**：`EPSV` / `PASV` 都返回 `425 Unable to open a passive connection: Permission denied`（`pure-ftpd -z` 没收窄 `-p` 范围）。必须 `curl -P -` 走主动模式
- **上传可靠**：8 MB 上传后设备端 `md5sum` = `836505bf7ac9444cdd2eaf10b5405e46`，与源文件**完全一致**
- **下载会静默截断**：同一文件下载回 6 091 736 B（应为 8 388 608），MD5 不符，**且 curl 退出码为 0**。这是最危险的一点：不校验就会拿一个残缺文件当完整的用

### 1.5 通道选型（结论）

**主力组合：telnet(命令) + HTTP/wget(下行) + telnet hex(上行，小文件)。** 三条都用实测验证过完整性。

FTP 的定位：**"原厂遗留的、可选的第二条下行通道"**。适合偶尔从 Mac 推文件、且不想开 HTTP 服务时；但必须遵守：

1. 必须 `-P -`（主动模式）
2. 路径前缀是 `/user`，不是 `/`
3. **下行必须校验 MD5**（实测会静默截断且退出码为 0）

**不要为了"多一条通道"而去打通 USB。** 内核实测 `USB_CONFIGFS=y` + `USB_LIBCOMPOSITE=y`，`musb-hdrc`/`sunxi_usb_udc` 驱动都在，但 `RNDIS`/`NCM`/`ACM`/`OBEX`/`HID` 全是 not set ⇒ USB 只能做 mass storage + MTP（拷文件），**给不了第二条命令通道**，解决不了任何现有瓶颈。且 `/sys/kernel/config/` 为空，configfs 尚未挂载。

---

## 2. 选包：浮点 ABI 是硬门槛（踩过最大的坑）

R7s 内核 `sun8i`，但**系统全是软浮点**。判据（`e_flags` 在 ELF 偏移 0x24）：

| 包 | e_flags | PT_INTERP | 结论 |
|---|---|---|---|
| 设备 `/lib/libc.so.6`、`/bin/busybox`、`qpeentry` | `0x05000002` | `/lib/ld-linux.so.3` | 软浮点 |
| 官方 **kobo**(armhf) 包 | `0x05000400` | `ld-linux-armhf.so.3` | ❌ 硬浮点，不兼容 |
| 官方 **kindle** 包 | `0x00050002` | `/lib/ld-linux.so.3` | ✅ 软浮点，可用 |

**为什么必须这么严**：hard-float 程序调用 soft-float libc 时，double 参数传递约定不同 → 数值全错。实测症状：

```
pow(2,10)   → 0.49999985734642     （应为 1024）
floor(3.7)  → 1.3330654897017e+17
math.max(1.5,2.25) → 144
```

这类错误**不会崩溃**，只会静默算错——所以必须靠 `ffi.abi("hardfp") == false` 主动验证，不能等它自己暴露。

```bash
# 快速判定某个 ELF 的 ABI
readelf -h <file> | grep -i flags      # 看 Flags 是否含 hard-float ABI
readelf -l <file> | grep interpreter   # 看解释器路径
```

---

## 3. 设备探测失败：KOReader 不认识 R7s

官方 Kindle 包启动即挂：

```
frontend/device.lua:50: Could not find hardware abstraction for this platform.
```

原因：`probeDevice()` 认平台全靠特征文件（`/proc/usid`→Kindle、`/bin/kobo_config.sh`→Kobo…），R7s 一个都不匹配。

### 解法（两处改动）

1. **新增端口** `frontend/device/r7s/device.lua`，继承 `Generic`
2. **probe 钩子**：在 `frontend/device.lua` 的 `probeDevice()` 里加自己的判据

R7s 的判据用「设备文件 + 硬件」而不是特征文件：

```lua
local function isR7s()
    if not lfs.attributes("/dev/disp") then return false end
    local f = io.open("/proc/cpuinfo", "r")
    if not f then return false end
    local info = f:read("*a"); f:close()
    return info ~= nil and info:find("sun8i", 1, true) ~= nil
end
```

### 第三个卡点：sunxi 后端有设备闸门

`ffi/framebuffer_sunxi.lua:302` 硬编码只放行 Kobo：

```lua
if self.device:isKobo() then
    ...
else
    error("unknown device type")
end
```

必须补一条路径。改法（`build/r7s/koreader-port/apply.sh` 里的 sed）：

```sh
sed -i 's/if self.device:isKobo() then/if self.device:isKobo() or self.device:isR7s() then/' \
    "$KO/ffi/framebuffer_sunxi.lua"
```

同时在 `frontend/device/generic/device.lua` 加 `isR7s = no,` 默认声明，否则 `self.device:isR7s()` 会报 nil。

---

## 4. 显示路径：fb0 是陷阱，实测三连

### 4.1 事实（全部设备实测，非推断）

| 项 | 值 |
|---|---|
| 内核 | `4.9.56`，`sun8i` |
| `/dev/fb0` | **1872×1404 横向**、32bpp、stride 7488、双缓冲（virtual 1872×2808） |
| 面板物理 | **1872×1404 横向**（DT `eink_height=0x57C=1404`；同 SoC 先例日志 `width=1872,height=1404`） |
| fb 属性 | `rotate=0`、`state=0`、`pan=0,0`。⚠️ `rotate` **可写**（写 1/2 均回读成功），但实测 `virtual_size`/`stride`/`bpp` **全不变** ⇒ 它只存值不改几何。~~驱动不代旋转~~ 是写入未验证前的暂定说法，应改为"该节点不是几何 oracle；是否影响 DE 扫描方向仍未知" |
| 触屏 | `goodix-ts` = **event3**（ABS 多点） |
| 按键 | power=`event0`(pmu1736-powerkey)、gpio=`event2` |
| disp/eink | `/dev/disp`、`/dev/ion`、`/dev/g2d` 齐备 |
| `/sys/kernel/debug/dispdbg` | **存在**（`name`/`command`/`param`/`start`/`info`，命令是**字符串**如 `command=enable`，当前 `name=lcd0`）。但只驱动 lcd0 的开关/电源，**没有图层状态回读**，所以 Kobo 的 wakeup 路径仍无解 |
| `/sys/kernel/debug/ion` | 存在，`clients/disp_ion-0` 只报**分配总量**（carveout 38862848 B），不报内容 → 读不到帧 |
| `/sys/kernel/debug/dma_buf/bufinfo` | 存在但 `Total 0 objects` |
| `/sys/class/disp/disp/attr/` | `boot_para`、`xres=284`/`yres=1415`（是失效的 de 模式值）、`disp`(0) 等；**没有 rotate**，`sys` 为空，`fresh_hz`/`colorbar` 读报 EIO |

### 4.2 fb0 抓图 = 全白（关键排除性证据）

`dd if=/dev/fb0 | gzip -9` → 21026304 B（=1872×2808×4B，尺寸吻合）→ gzip 后仅 20 KB，MD5 校验通过，转 PNG 后**全白无墨**。

**推论**：KOReader 根本不写 fb0。它走 `ION buffer + disp layer`（`y8_fd=ion.fd`、`layer_id=1`、`DISP_FORMAT_8BIT_GRAY`），画面在独立图层。

> 所以「抓 fb0 看方向」这条路是**错的**。要 dump 就 dump KOReader 自己的 bb。

**补充复测（同日，KOReader 未运行、屏上仍是标定图时）**：`dd if=/dev/fb0 | gzip -9 | wc -c` = **20522 B**，与上一轮**字节数完全相同**。

既然屏上两轮显示的是两张完全不同的图，而 fb0 两次都是同一份全零内容，则 fb0 在此设备上是**恒零的诱饵节点**，不是扫描输出源（连原厂 Qtopia 也不走它）。推论：

- 「残影在 fb0 里」这类假设可以永久排除，不必再抓 fb0
- 面板上的内容只可能来自 disp layer → 要判断方向/残影，只能看面板本身或 dump ION buffer

### 4.3 用内部缓冲 dump 真实像素

KOReader 自带 `bb:writePNG()`。写个独立脚本直接构造 framebuffer 实例（**不要**走 `frontend/device.lua`，它依赖 `G_reader_settings` 全局量，独立运行时是 nil）：

```lua
package.path  = "common/?.lua;frontend/?.lua;" .. package.path
package.cpath = "common/?.so;" .. package.cpath
require("ffi/loadlib")
local BB = require("ffi/blitbuffer")
local dev = { isKobo=function() return false end, isR7s=function() return true end,
              isKindle=function() return false end, hasKeys=function() return false end }
local fb  = require("ffi/framebuffer_sunxi"):new{ device=dev, debug=function() end,
                                                   boot_rota=3 }
print(string.format("geom %d %d rota %s", fb:getWidth(), fb:getHeight(), tostring(fb.g2d_rota[0])))
fb.bb:writePNG("/tmp/ko_screen.png")
```

实测输出：`geom 1404 1872 rota 270` —— 逻辑缓冲确为竖屏，G2D 旋转量 270°。

### 4.4 定方向的正解：画非对称标记

旋转 4 个值视觉差异极大，**不要靠猜**。在缓冲里画「左上角实心方块 + 正中 L 形（竖条+向右横脚）」，一次刷屏，用户回报方块在哪个角即可反推 `boot_rota`。

```lua
local w, h = fb:getWidth(), fb:getHeight()
fb.bb:fill(BB.COLOR_WHITE)
for y=60,300 do for x=60,300 do fb.bb:setPixel(x,y,BB.COLOR_BLACK) end end
local cx, cy = w/2, h/2
for y=cy-380,cy+380 do for x=cx-300,cx-170 do fb.bb:setPixel(x,y,BB.COLOR_BLACK) end end
for y=cy+250,cy+380 do for x=cx-300,cx+460 do fb.bb:setPixel(x,y,BB.COLOR_BLACK) end end
fb:refreshFull(0, 0, w, h)
```

映射关系 —— **别再用"角落→rota"对照表**（本文上一版那张表是推的，已被实测推翻）。正确做法是读特征反解：

1. `g2d_rota` 的单位是**顺时针角度**：`g2d_rota=270` 时内容在面板上表现为**逆时针转 90°**
2. `boot_rota=3`(CCW) 下实测的映射是 `panel_x = buf_y`、`panel_y = 1872 - buf_x`
3. 更要命的是尺寸：1404×1872 的内容转 90° 后是 **1872×1404**，塞进 1404×1872 的窗口 → 一侧裁掉 468 列、另一侧**顶部恒定 468 行（25%）没被图层覆盖**，那里停着上一帧画面

实测（2026-10-17，照片顺时针转 90° 后测量，面板 1404×1872 ↔ 照片 605×765 px）：

| 特征 | 缓冲坐标 | 面板实测 | 映射推出 |
|---|---|---|---|
| 方块（缓冲左上） | x 60..300, y 60..300 | x 70..313, y 1578..1835 | x 60..300, y 1572..1812 ✓ |
| L 竖笔 | x 402..532, y 556..1316 | x 545..1300, y 1334..1505 | x 556..1316, y 1340..1470 ✓ |
| L 的横脚 | x 402..1162, y 1186..1316 | x 1137..1300, y 746..1505 | x 1186..1316, y 710..1470 ✓ |
| 顶部未覆盖带 | — | 高 205 px = **约 475 行** | 1872−1404 = **468 行** ✓ |

结论（**已被 §4.9 推翻**）：当时判为 `boot_rota` **只能取 0 或 2**（偶数，内容与窗口才 1:1；奇数会把 1404×1872 转成 1872×1404 塞不进等大的窗口）。

> ⚠️ 两处都要撤回：① §4.8 已证明 `FB_ROTATE_UR` 未被证实；② **"必须取偶数"本身是错的** —— §4.9 实测 `KO_ROTA=0` 与 `1` 的缓冲 md5 完全相同，缓冲区永远是 1404×1872，`boot_rota` 只改扫描输出阶段的 G2D 角度。偶数约束不存在，而且恰恰相反：面板是横屏，**必须取奇数**。
>
> 唯一还站得住的是那张表里的一行：`1872−1404 = 468` 与照片里 205px（≈475 行）的未覆盖带吻合。这个数值巧合现在是 §4.9 的主要证据之一。

### 4.5 两个必须避开的 Lua API 坑

- **没有 `fillRect`**，是 `paintRect(x,y,w,h,value)`
- **8bpp 缓冲必须传 `Color8` 对象**（`BB.COLOR_BLACK` 本身就是 `Color8`），传亮度数字会报
  `attempt to compare 'number' with 'struct Color8'`
- **`print` 被 KOReader 重定向**，调试输出走 `io.stderr:write`，否则什么都看不到

### 4.6 标定工具：`build/r7s/koreader-port/orient-marker.lua`

比「画个方块问在哪个角」更硬的版本，一次刷屏能同时读出三件事：

| 图案（缓冲坐标） | 用途 |
|---|---|
| 四边 20px 黑框 | **覆盖探针**：面板若缺边，说明 disp layer 没铺满整屏（见 §5.2 的尺寸假说） |
| 左上实心方块 / 右上尖朝上三角 / 右下实心圆 / 左下十字 | 四个互不相同的字形 → 报告「谁落在哪个物理角」即得完整置换，可直接反解旋转，不依赖任何"角落→rota"对照表 |
| 正中大箭头指向缓冲上边缘 | 方向判据 |

```sh
# 设备端（cwd 必须是 /user/koreader）
KO_ROTA=0 ./luajit /tmp/ko-port/orient-marker.lua
```

两个必须注意的点（都踩过）：

- 脚本开头必须 `require("ffi/loadlib")`：`bb:writePNG()` 走 `ffi/png.lua` → `ffi.loadlib("lodepng")`，缺这步会在**刷屏之前**抛错，白跑一趟
- PNG dump 放在 `refreshFull` **之后**并 `pcall` 包住：面板才是交付物，dump 失败不许拖累刷屏

实测输出（`KO_ROTA=0`）：`geom 1404x1872 effective_g2d_rota 0` → `disp_update: 1404x1872 region @ (0, 0) (WFM: 4 [flash: true])`。
`DISP_EINK_WAIT_FRAME_SYNC_COMPLETE` 回报 `Operation not permitted`，不影响提交更新（R7s 内核不放这个 ioctl）。

---

### 4.7 无人在场的判定方法：拿缓冲真值去比对，而不是靠肉眼看照片

**这条路已经跑通了**（2026-10-17 实测），所以方向/覆盖率这类几何问题**不需要人拍照取证**：

```bash
# 1) 设备端 dump（orient-marker.lua 已经自动做了）
# 2) 回传
(printf 'gzip -c /tmp/orient-marker.png | od -An -v -tx1 | tr -d " \\n"; echo\n'; sleep 10) \
  | LC_ALL=C nc -w 16 192.168.1.8 2323 | LC_ALL=C tr -cd '\11\12\15\40-\377'
# 3) Mac 侧还原（取最长 hex 串 → gzip -dc → PNG）
```

实测：设备 `/tmp/orient-marker.png` md5 `56b7518fac75c658eb9ee0b17e0a0b67`，回传后**逐字节一致**，PNG 是 1404×1872 真位图。

**有了缓冲真值，判定就不该再依赖肉眼**。用缓冲真值可断言：四边框暗像素占比（本例四边均 1.000）、各字形质心（方块 279.5,279.5 / 三角 1123.5,332.8 / 圆 1124,1592 / 十字 279.5,1591.5 / 箭头 701.5,864.2）。

### 4.8 ⚠️ 照片与缓冲真值对不上：图层呈现方式仍未知（未解决）

把 UR 那次的照片与缓冲真值逐项比对，结果**自相矛盾，无法定论**。

**先说方法论错误**（我自己犯的，别重复）：最初直接拿照片像素的质心去和缓冲坐标比、用 90 px 容差判"匹配/不匹配"。这是错的——照片有自己的缩放（≈0.87）和偏移，必须当成**刚性拟合**来做：先由已知长度求出统一尺度，再把平移吸收掉，然后比对残差。

正确的做法（8 种候选变换，统一尺度 0.9143，平移已吸收）：

| 变换 | 残差 (px) | 备注 |
|---|---|---|
| **ccw90** | **22.3** | 最优，领先 20 倍以上 |
| id（不变） | 560.5 | |
| mirror-x | 535.9 | |
| mirror-y | 501.0 | |
| transpose | 506.2 | |
| anti-transpose | 465.0 | |
| 180 | 549.2 | |
| cw90 | 784.5 | |

映射式：`photo = 0.9143 * (buf_y, 1403 - buf_x) + (245.5, 490.8)`

**所以最优假设是 CCW90，而不是代码里写的 `FB_ROTATE_UR`。**

**但它仍未被证实**，因为：

1. 照片里只检出**三个**深色连通域（面积 109483 / 81666 / 36496），而我画了**五个**字形（方块/三角/圆/十字/箭头）。少了两个，身份无法确定。
2. ccw90 下三角的逐点误差 48 px，明显高于箭头的 22 px。
3. 行列投影找到的长直线（abs y≈160 / y≈563 / y≈1953、x≈1535）如果当作标定图的边框，则推得尺度 1.277、需要 2390 px 宽——在 1600 px 的照片里不可能。**说明那些线是 bezel 和 Qtopia 界面，不是画上去的框。**
4. ccw90 预测面板在照片里是 1712×1793 px（宽高比 0.955），既不是竖屏的 0.750 也不是横屏的 1.333。

**现象层面的硬事实**（与解释无关）：

- **同一屏上同时出现 KOReader 图形与原厂 Qtopia 顶栏**（"Wi-Fi 设置"标题栏横贯顶部）→ 「Qtopia 只是没被覆盖」不成立
- 照片有明显的透视畸变和反光，几何测量本身不可靠

**当前状态**：图层如何被呈现到面板上仍未知。候选排查项：`screen_win` 与实际扫描方向的协商、`layer_id`（1 vs 0）、`fb.fd` vs `y8_fd`、panel 自身 `rotate` 属性（`/sys/class/disp/disp/attr/` 里**没有** rotate 项，`xres=284 yres=1415` 是 de 模式残留值）。

> 教训（两条，都写在前面）：
> ① 上一轮曾用"照片测到的边带高度 = 1872−1404"就宣布方向定死。那是在**没有缓冲真值**的前提下做的，而且从未验证照片里的图形确实是 KOReader 画的。
> ② 有 dump 能力后，**必须用真值比对，不能用肉眼测量替代**；比对时**必须拟合尺度与偏移**，不能直接套容差。

### 4.9 把方向"推"出来：面板其实是横屏（本轮新证据）

§4.8 卡在"图层怎么呈现"这个未知上。换一条路：**不问图层，先问面板本身是什么形状**，答案有三处独立互证。

**① 面板物理为 1872×1404（横屏）**

| 证据 | 数值 | 读法 |
|---|---|---|
| `fb0/virtual_size` | `1872,2808` | 2808 = 2×1404（双缓冲）；stride 7488 B = 1872×4 B ⇒ 扫描行宽 **1872 px** |
| DT `soc@…/lcd0@01c0c000/eink_height` | `0x0000057C` = **1404** | 墨屏门线数（同组 `eink_width=0x780`=1920，是补到 1920 的行缓冲） |
| `goodix-ts` 量程 | `ABS_MT_POSITION_X` 0..**1872**、`Y` 0..**1404** | 触摸板原生就是横屏 |

**② KOReader 自己把轴换成了竖屏。** `ffi/framebuffer_ion.lua:50` 的 `fbinfo_sunxi_fixup`：

```lua
if bit.band(vinfo.rotate, 1) == 1 then  -- odd → landscape: x=max, y=min
else                                    -- even → portrait:  x=min, y=max
```

而 `init()` 第 174 行无条件写死 `self._vinfo.rotate = C.FB_ROTATE_UR`（注释：*the actual value returned by the ioctl is meaningless on sunxi*）。于是走偶数分支，把驱动的 1872×1404 **换成 1404×1872**，`screen_win` 也随之是 1404×1872。

**③ 所以必须有一段 90° 的 G2D 旋转。** `_computeG2DAngle()`：`g2d_rota[0] = (boot_rota - vinfo.rotate) & 3 * 90`，顺时针角度。`vinfo.rotate` 恒为 0，故 `g2d_rota = boot_rota * 90`。竖屏缓冲要落到横屏扫描上，只能是 90 或 270 ⇒ **`boot_rota` 必须取奇数**。

**④ 只剩符号，而照片给了它。** §4.8 的刚性拟合里 ccw90 残差 22 px、其余 500+ ⇒ g2d 270 ⇒ `boot_rota = 3 = FB_ROTATE_CCW`。

于是 `device-r7s.lua` 的默认值从 `FB_ROTATE_UR` 改回 `FB_ROTATE_CCW`。

**同时推翻"只能取偶数"** —— 实测：

```
KO_ROTA=0 → geom 1404x1872  effective_g2d_rota 0
KO_ROTA=1 → geom 1404x1872  effective_g2d_rota 90
两次 calib dump 的 md5 都是 a56ed543bc2e56591908b2a209d51e5c（逐字节相同）
```

⇒ `boot_rota` **完全不碰缓冲区**，只改扫描输出阶段的角度。推论很重要：**任何缓冲 dump 都不可能看出方向**，这也是 §4.8"照片对不上"的一部分原因——拿缓冲去对照片，本来就不该期望能对上。

**这条链的弱点**（别当成已证）：③④ 假设驱动把 `screen_win` 当成"旋转后空间"来解释。若它其实按未旋转空间解释，则整条推理回到原点。所以仍需一次目视，只是从"四选一盲猜"变成"验证一个推出来的值"。

### 4.10 一次目视定方向的工具：`calib`

```bash
python3 tools/r7s_verify.py calib              # 0→1→2→3 各刷一次
python3 tools/r7s_verify.py calib --only 3     # 只刷一个
```

`calib-marker.lua` 画的东西：**缓冲左上角一块实心黑块，块里一个白色向上箭头**，四边 12px 细框（覆盖探针），另外三角/圆形/十字各占一角。两个关键设计：

- **先清屏再画**：Phase 1 全白 + 独立波形 + 2 s，把上一帧（原厂 UI / 上一次旋转）先压掉，否则观察被残留污染；
- **问绝对问题，不问相对问题**：只看"黑块在哪"，不查"哪个字形落在哪个角"——后者要用到正负号，而正负号正是未知量，属循环论证。

判读：黑块在**设备左上角** ⇒ 该 `KO_ROTA` 正确；在别的角 ⇒ 块里的箭头仍指示"它以为的上"。

### 4.11 触摸面板的真值：`touchprobe`

```bash
python3 tools/r7s_verify.py touchprobe     # 默认 /dev/input/event3
```

用 `EVIOCGBIT` + `EVIOCGABS` 读驱动自报的能力与量程（不靠点屏猜）：

```
device   : goodix-ts
id       : bus=0018 vendor=dead product=beef version=28bb
EV_ABS axes present: ABS_MT_TOUCH_MAJOR/WIDTH_MAJOR/POSITION_X/POSITION_Y/TRACKING_ID
  ABS_MT_POSITION_X min=0 max=1872
  ABS_MT_POSITION_Y min=0 max=1404
SPAN     : X=1873  Y=1405  (X is the LONG axis)
MT_B     : no
```

**这张表推翻了一个隐含假设**：这台机器**没有** `ABS_X`/`ABS_Y`，**没有** `ABS_MT_SLOT` —— 是 MT-A（靠 `SYN_MT_REPORT`/`SYN_REPORT` 收尾）。

⚠️ **但「没有 `BTN_TOUCH`」这句是错的（2026-10-19 22:57 纠正）**。上面的表读的是 `EVIOCGABS`，
它只列**轴**，根本不含按键位。判按键要看 `EVIOCGBIT(EV_KEY)` / `capabilities/key`，实测
`goodix-ts` 的 key 位只有一个：`400 0 0 0 0 0 0 0 0 0 0`（本内核按 32 位字、高位在前打印，
首字 `0x400` ⇒ bit 330 = `BTN_TOUCH`）。抓包 435 个事件、12 次点击，`EV_KEY` 全部且只有
`0x14a`，每次点击一按一抬。所以「等 `BTN_TOUCH` 的代码永远收不到事件」不成立——`device-r7s.lua`
和 `evfilter.lua` 一直在用 `BTN_TOUCH=0` 做抬起，而且是对的。`chooser.sh`（已归档）改用 `SYN_REPORT`
收尾依然成立，但理由不是「没有 BTN_TOUCH」，而是「一帧一个触点更贴近 MT-A 语义」。

### 4.12 传文件的新通道：heredoc 明文推送

`printf` 在 Mac 上执行，`%` 要写成 `%%`、`$` 要转义 —— 这个坑踩了两次（`date +%s` 变成 `date +`）。`tools/r7s_verify.py` 里的 `send_raw()`/`push_file()` 改成把脚本写进临时文件再 `cat file; sleep N | nc`，**零转义**：

```python
push_file("/tmp/ko-port/x.lua", open("x.lua","rb").read())   # 返回设备端 md5
```

两个实现细节都是必需的：`cat file; sleep N`（macOS 的 `nc < file` 在 stdin EOF 时立刻拆连接，回包收不到）、以及 heredoc 结尾**不能无条件补换行**（会多一个空行，md5 就对不上）。

注意设备**没有** `base64` applet，所以绕不开文本通道；hex 回传仍然只用于往 Mac 拉。



### 4.9 定论：驱动做的是"转置"，不是"旋转"（2026-10-17）

§4.4 / §4.8 一直在问「该用哪个 `boot_rota`」。这个问法本身就错了：**方向不由 `boot_rota` 决定**。

**决定性实验**：同一张标定图，`g2d_rota` 分别取 0 与 270 提交，屏上**完全一致**；配合 A/B trace
（839 个 `disp_*`/`de_*`/`g2d_*`/`eink_*` 函数，`KO_ROTA=0` 与 `1` 的函数集合差集为空）⇒
`update.rotate` 在本固件上不产生任何可见效果。

**真正的机制**（用一张半屏黑图测出，两个点互证）：

| 观察 | 数值 |
|---|---|
| 缓冲左半黑（`x < 702`）落在屏上 | 底部 702 px 高的一条，`y ∈ [1170, 1872]` |
| 缓冲白块中心 `(351, 936)` 落在屏上 | `(940, 1513)` |

⇒ `物理x = 缓冲y`、`物理y = 1872 − 缓冲x`。这是**转置**，并且意味着**缓冲第 1404..1872 行永远不上屏**。

内核日志自己写明了原因：

```
[DISP] copy_8bpp_to_img,line:729:
h=1404,w=1872, area(0,0)~(1407,1403)
```

驱动画布是横屏 1872×1404，而我们喂的是竖屏 1404×1872，它只能转置。

**顺带解释了 `468`**：`1872 − 1404 = 468`。§5 里"顶部 468 行没有图层覆盖"不是残影、也不是图层尺寸问题，
而是**裁切**——被丢掉的正是缓冲最后 468 行。

**解法**（已落地，屏上验证通过）：

1. `_vinfo.rotate = FB_ROTATE_CW` → `fbinfo_sunxi_fixup` 走奇数分支，ION 缓冲变成 1872×1404；
2. `bb:setRotation(1)` → blitbuffer 逻辑尺寸仍是 1404×1872，UI 照旧按竖屏坐标绘制，像素落地时旋转；
3. `g2d_rota` 取 0，不再依赖驱动旋转。

离线校验（不需要看屏）：逻辑 `(10,20)` 在 `setRotation(1)` 下落到原始 `(1851,10)`，与屏上实测映射一致。
代码在 `build/r7s/koreader-port/device-r7s.lua` 的 `Device:init()`；复现脚本 `panel-test.lua 1 page`、`rot-probe.lua`。

---

## 5. 残影与残帧

### 5.1 全屏刷新不足以消残影

启动时补一次全刷（已加入端口代码）：

```lua
self.screen:refreshFull(0, 0, self.screen:getWidth(), self.screen:getHeight())
```

日志确认已执行：

```
DEBUG refresh: full 0 0 1404 1872 nil
DEBUG disp_update: 1404x1872 region @ (0, 0) (WFM: 4 [flash: true])
```

但**残影仍在**。原因见 §5.2 —— 不是刷得不够，是那部分根本没被图层覆盖。

### 5.2 「残影」曾被判为"图层没铺满"——**§4.8 推翻了那个论证，§4.9 给出了新解释**

当时的假说：`framebuffer_ion:init()` 里 ION 缓冲是 **1404×1872**（fixup 后竖屏），`setupSunxiLayer()` 设的 `screen_win` 也是 **1404×1872**；而 `boot_rota=3` 让 G2D 转 270°，内容变成 **1872×1404** 塞进 1404×1872 的窗口，于是：

- 一侧裁掉 468 列
- 另一侧 **顶部 468 行没有任何图层覆盖** → 那里保留上一帧 Qtopia 画面

支持它的三条观察：边带下沿笔直；高度 205 px ÷ 0.409 ≈ 475 行 ≈ `1872−1404 = 468`；露出的是 Qtopia 整屏页的最上面 468 行。

**但 §4.8 证明这条链条的第一环就断了**：新照片里**同一屏同时出现了 KOReader 图形和 Qtopia 顶栏**，且面板呈横向布局。如果真是"顶部 468 行没被覆盖"，KOReader 的图形不该和 Qtopia 的标题栏以这种方式共存；而且当时并未验证照片里的图形确实是 KOReader 画的。

**仍然成立的只有**：

- **不是**墨水屏没全刷 —— 日志里 `WFM: 4 [flash: true]` 就是全屏闪刷，已提交
- ~~`boot_rota` 必须取偶数~~ —— **已证伪**，见 §4.9

**§4.9 的新解释**：`1872−1404 = 468` 不是"图层没铺满"，而是**尺寸差**。若 G2D 没旋转（`g2d_rota=0`），1404 宽的竖屏缓冲落在 1872 宽的横屏扫描上，一边留下 468 px 的旧内容条带、另一边裁掉 468 行。这与"方向取错"是同一件事，方向定死（`boot_rota=3`）后应一并消失。

**待查**：`screen_win` 是被驱动按旋转后空间还是未旋转空间解释的。这决定 §4.9 的推理成不成立，需要用 §4.7 的真值比对法排除，而不是继续看照片猜。


### 5.3 传输截断的特征

hex 传输 42 MB 字符时只到 15 MB 就停（telnet 通道容量上限）。**别试图传大文件**，先 gzip —— 墨水屏图像压缩率极高（21 MB → 20 KB）。

---

## 6. 已排除的假设（别重复踩）

| 假设 | 结论 | 证据 |
|---|---|---|
| `/sys/power/auto_suspend` 是休眠入口 | ❌ 该文件不存在，原厂脚本里是遗留空操作 | 实测 |
| `resume` 脚本会恢复 WiFi | ❌ 不恢复；且实测 `/tmp/wakeuptime` 不存在，说明唤醒根本没触发 resume | 实测 |
| 官方 kobo 包 glibc 兼容即可用 | ❌ glibc 兼容 ≠ 浮点 ABI 兼容 | 浮点全错实测 |
| 抓 fb0 能看方向 | ❌ fb0 恒零，是诱饵节点（两轮不同画面、字节数完全相同） | 抓图实测 |
| 「残影」是 Qtopia 在另一图层叠加合成 | ❌ 该解释依赖"照片里只有 KOReader 内容"，已被 §4.8 推翻（新照片两者共存） | 照片 + 缓冲真值比对 |
| 「残影」= 顶部 468 行无图层覆盖 | ⚠️ 未证实。几何上说得通，但与新照片的现象对不上 | 照片 + 缓冲真值比对 |
| 「方向已定死为 `FB_ROTATE_UR`」 | ❌ 已改判为 `FB_ROTATE_CCW`：面板是横屏（§4.9 三处互证），竖屏缓冲必须转 90/270 ⇒ `boot_rota` 取奇数，且照片刚性拟合指向 ccw90 |
| **「`boot_rota` 只能取偶数」** | ❌ **已实测证伪**：`KO_ROTA=0` 与 `1` 的 dump md5 完全相同（`a56ed543…`），缓冲区恒为 1404×1872。旋转只作用于扫描输出，不碰缓冲（§4.9） |
| **「面板物理是 1404×1872 竖屏」** | ❌ 三处互证是 **1872×1404 横屏**：fb0 virtual 1872×2808、DT `eink_height=1404`、触摸量程 1872×1404。竖屏是 KOReader 的 fixup 换轴换出来的（§4.9） |
| **「读触摸靠 `BTN_TOUCH`/`ABS_X`」** | ❌ 本机无 `ABS_X`/`ABS_MT_SLOT`，MT-A 协议（§4.11）；但 **`BTN_TOUCH` 是有的**（2026-10-19 纠正）——直接读 `ABS_X` 收不到，读 `BTN_TOUCH` 收得到 |
| **「`/sys/kernel/debug/dispdbg` 不存在」** | ❌ 存在，但只驱动 lcd0（§4.1）；仍无可用的图层回读 |
| 「用固定像素容差比对照片」 | ❌ 必须先拟合尺度+偏移（照片缩放 ≈0.87），否则结论无效 | §4.8 方法论 |
| 「角落→KO_ROTA」对照表（左上=0/右上=1…） | ❌ 纯推理产物，与实测不符；`g2d_rota` 是顺时针角度 | 实测反解 |
| advisor 的设备细节可信 | ❌ 其称 `/sys/power/auto_suspend` 是休眠入口，实测不存在 | 实测 |

> 教训：设备细节一律以实测为准。advisor/文档里的设备断言要先验证再用。

---

## 7. 回退路径

```sh
# 停 KOReader
killall -9 luajit

# 还原原厂 UI
/opt/script/startqpe_guowen_v6 &

# 还原 KOReader 被改的文件（apply.sh 每次改动都留了备份）
cd /user/koreader
for f in frontend/device.lua frontend/device/generic/device.lua ffi/framebuffer_sunxi.lua; do
    [ -f "$f.r7sorig" ] && mv "$f.r7sorig" "$f"
done
rm -f dump_screen.lua orient.lua dump2.lua   # 临时调试脚本

# 彻底回退开机引导（overlayfs 下 rm 会留 whiteout，必须补回软链）
mount -o remount,rw /opt
rm -f /opt/script/startqpe
ln -s startqpe_guowen_v6 /opt/script/startqpe
mount -o remount,ro /opt
```

---

## 8. 脚本层面的设备兼容坑

| 坑 | 症状 | 修法 |
|---|---|---|
| busybox `dirname --` | `dirname: unrecognized option` → `SCRIPT_DIR` 空 → `//luajit` | 去掉 `--` |
| busybox grep 无 `-x` | `grep: invalid option -- 'x'` | 用 `grep -E "^pat$"` |
| busybox 1.18 无 `base64` | 只能用 `od`/`hexdump` + `awk` | 见 §1.3 |
| 设备无 `nc`/`httpd` | 反向传输只能走 telnet 文本 | 见 §1.3 |
