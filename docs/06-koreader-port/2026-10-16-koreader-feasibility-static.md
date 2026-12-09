# R7s × KOReader 可行性：静态验证结论（2026-10-16）

状态：**glibc 阻塞已解除**，官方构建可直接用；剩余不确定项只有 fb 刷新与触控，需设备在线实测。

---

## 一、决定性结论：不需要交叉编译

原 spec 的 M1 风险表写着「设备 EGLIBC 2.13 太老，KOReader 构建跑不起来」，
**实测证明这个判断是错的**。

对官方 `koreader-kobo-v2026.07.1.zip`（唯一可直接取到的 armhf 官方包）做全量 ELF 符号版本扫描：

| 对象 | 最高 GLIBC 需求 |
|---|---|
| `luajit` | 2.4 |
| `fbink` | 2.4 |
| `libblitbuffer.so` | 2.4 |
| `libkoreader-input.so` | 2.9 |
| `libzmq.so.5` | **2.12** ← 全局最高 |
| 其余 20+ 库 | ≤ 2.8 |
| **设备实际 EGLIBC** | **2.13** |

- 最高需求 **2.12 ≤ 设备 2.13** → 兼容
- 无任何 `GLIBC_PRIVATE`（私有符号必然运行时失败）
- `libstdc++.so.6` 随包自带（GLIBCXX_3.4.33 / GCC 13），不依赖设备 libstdc++

**为什么官方包反而比"自编"更老**：koxtoolchain 为 e-Ink 设备构建时目标是设备自身的
旧 glibc，不是构建机的。Porting.md 也明说了这一点。所以设备老 ≠ 构建新。

复现命令：

```bash
cd build && ./check-koreader-glibc.sh   # PASS: 2.12 <= 2.13
```

## 二、②③ 诉求：weread.koplugin 已内置，无需自研

`finlater/weread.koplugin`（AGPL-3.0）的 README 原文：
「支持同步进度同步，**阅读时长同步和统计**」。

源码已核对 `weread/lib/read_report.lua`：

- 接口：`POST https://weread.qq.com/web/book/read`（网页版官方上报，非逆向）
- `rt` 字段 = 本次上报秒数；签名 `sg = sha256(ts + rn + reader.token)`
- 默认 30s 间隔，`MIN_INTERVAL_SECONDS = 10`，`JOB_TIMEOUT_SECONDS = 180`
- 「仅在阅读时上报」开关、失败自动续期 Cookie

→ spec 的 M3 整条删除。原 §1 表格「③ 自实现心跳」这条**推翻**。

## 三、剩余阻塞：fb 刷新路径 —— **已被镜像推翻，见下**

> ⚠️ 本节结论已过时。镜像实证显示 R7s 内核就是全志 `sunxi/disp2` + 国文自研 eink
> 波形控制（GC16/GLR16/A2），与 Kobo 同框架。
> 详见 [2026-10-16-partition-image-koreader-entry-mystery.md](2026-10-16-partition-image-koreader-entry-mystery.md) §四。

KOReader 的 e-Ink 帧缓冲有三个实现：

| 实现 | 适用 | 对 R7s |
|---|---|---|
| `framebuffer_mxcfb.lua` | NXP i.MX 设备 | ✗ |
| `framebuffer_einkfb.lua` | 旧 einkfb（4bpp/8bpp + 厂商 ioctl） | 候选 |
| `framebuffer_sunxi.lua` | 全志 sunxi | **有，但是 Kobo 专用 hardcode** |
| `framebuffer_linux.lua` | 标准 fb，FBIOGET/VSCREENINFO | R7s 实测走这条 |

`framebuffer_sunxi.lua` 的 `init()` 里有：

```lua
if self.device:isKobo() then
    require("ffi/sunxi_kobo_h")
    ...
else
    error("unknown device type")
end
```

所以 R7s 不能直接复用 Kobo 的 sunxi 路径。**这是需要实机确认的核心问题**：

R7s 的 fb 有 `FB_DEFERRED_IO`（spec §2 实测），意味着写 fb 即触发刷新。
若内核已封装好波形控制，`framebuffer_linux.lua` 的 generic 路径可能直接可用；
若刷新需要 `DISP_EINK_UPDATE2` ioctl 而设备未开放该 ioctl，则显示能出但刷新质量差。

**判定方法**（设备联网后一条命令即可）：

```bash
# 1. 看有没有 EPD ioctl
cat /sys/kernel/debug/dispdbg/name 2>&1
# 2. 看 fb 驱动名与是否 deferred
cat /sys/class/graphics/fb0/name 2>&1
cat /proc/cmdline 2>&1 | tr ' ' '\n' | grep -i fb
```

## 三之二、原厂已内置 KOReader 加载器（镜像实证）

`/opt_orig/script/koreader.sh` 通过 loop 挂载 `/user/koreader.img` 并执行
`./luajit reader.lua` —— 标准 KOReader 结构。但 `koreader.img` 未随固件投放，
所以设置里看不到入口。详见 [2026-10-16-partition-image-koreader-entry-mystery.md](2026-10-16-partition-image-koreader-entry-mystery.md)。

## 四、比编译更值得先查的事：原厂是否已内置 KOReader —— ✅ 已确认

**镜像实证结论**：`/opt_orig/script/koreader.sh` 确实存在，走 loop 挂载
`/user/koreader.img` + `./luajit reader.lua`。加载器在，但 `koreader.img` 未投放，
所以设备上**看不到入口**（已与你的实测一致）。

**这反而是机会**：原厂机制可以白拿 —— 只要把官方包做成 `koreader.img` 放进 `/user/`，
原厂 `koreader.sh` 就能挂载启动，退出清理也有 `clear_koreader` 现成脚本。

## 五、所以 M1 的正确顺序变了

原计划：下载 armhf 包 → 测 glibc → 部署 → 适配。

实际应该是：

1. **翻 R7s 设置，找「KOReader设置」**（2 分钟，可能直接结束 M1）
2. 找不到 → 用官方 kobo 包当通用 Linux 包（已验证 glibc 兼容）
3. 启动报 fb 错 → 查 `dispdbg` / fb ioctl，决定走 einkfb 还是 generic
4. UI 出来后装 `weread.koplugin`，①②③ 一次到位

## 六、回答「不在电脑边能不能推进」

能，且已经在推进。本轮在无设备、无 Docker 的 macOS arm64 上完成了：

- 取到并扫描官方 armhf 构建的全部 ELF 符号版本（纯静态，不需要设备）
- 读源码确认插件时长上报机制
- 把判定固化成 `build/check-koreader-glibc.sh`，换台机器 clone 仓库即可复现

**不能做的**：fb 刷新质量、触控、EPD 波形、开机自启 —— 这些必须真机。
