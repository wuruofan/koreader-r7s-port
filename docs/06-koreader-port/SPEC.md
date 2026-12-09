# Spec：R7s 微信读书改造（KOReader 路线）

**状态**：M0 调研完成，M1 待启动 | **更新**：2026-10-16

---

## 1. 目标

在**不刷 Android**的前提下，让国文 R7s 支持微信读书，覆盖三个诉求：

| # | 诉求 | 实现落点 |
|---|---|---|
| ① | 微信读书读书 | KOReader + weread 插件（网页版 API 下载书架书籍） |
| ② | 同步笔记/进度 | weread 插件的进度/笔记同步能力 |
| ③ | 阅读时长累计 | ✅ **weread 插件内置**（`read_report.lua`，走 `POST /web/book/read` 官方上报，默认 30s 间隔） |

### 非目标

- **Android ROM 路线封存**：墨水屏版微信读书 minSdk=24（`com.tencent.weread.eink` 2.1.2 实测解析），低版本 Android 装不上；编 armv7 Android 7 ROM 成本高（用户有 ROM 经验，明确否决）且 919MB 无 GPU 体验差
- 不做时长硬刷/绕风控（官方明确检测异常时长，上报节奏保守）

## 2. 已实测事实（方案依据）

| 项 | 实测值 | 意义 |
|---|---|---|
| SoC/内核 | sun8iw15p1，Linux 4.9.56，armv7，4×A7 | KOReader armhf 目标平台 |
| RAM | 919MB，swap 0 | KOReader 足够（软渲染） |
| GPU | 无（内核无 Mali） | 只能软渲染 → 否决 Android 的主因之一 |
| fb/EPD | fb0~7 标准接口（blank/pan/rotate/stride）+ 全志 disp 属性（fresh_hz/xres/yres），`FB_DEFERRED_IO` | 写 fb 即触发刷新，KOReader 可直接驱动 |
| 分辨率 | **1404×1872**（设备「关于本产品」实拍 300PPI 7.8"；此前记录的 1872×2808 有误） | 竖屏，KOReader 自定义分辨率支持成熟 |
| libc | EGLIBC 2.13（2011 年） | ✅ **已解除**：官方 armhf 构建实测最高只需 GLIBC_2.12，兼容（见 2026-10-16-koreader-feasibility-static.md） |
| 网络 | `weread.qq.com` 设备侧 DNS 解析成功，busybox 有 wget/ping | TLS 由 KOReader 自带库处理 |
| root | onupload.lua RCE 已有 | 部署自由 |

## 3. 里程碑

### M1 — KOReader 在设备上跑起来（地基）

- ✅ **原厂加载器已确认存在**：`/opt_orig/script/koreader.sh` loop 挂载 `/user/koreader.img` 后跑 `./luajit reader.lua`；退出有 `clear_koreader`。设备上看不到入口是因为 `koreader.img` 未随固件投放
- **部署路径**：把官方 `koreader-kobo-v2026.07.1.zip` 打成 `koreader.img` 放进 `/user/`，沿用原厂机制启动（不必自己发明启动/退出流程）
- ✅ glibc 前置已验证：`build/check-koreader-glibc.sh` → PASS（最高需求 2.12 ≤ 设备 2.13，镜像实证 `libc-2.13.so`）
- ✅ fb/EPD 已实证：内核为全志 `sunxi/disp2` + 国文自研 eink manager，波形模式 `GC16/GLR16/A2_IN/A2_OUT` 与 Kobo 同框架；`dispdbg` debugfs、`eink_fresh_hz` 属性均在
- 待实测：ioctl 号是否一致 → 若不一致只需改 `framebuffer_sunxi.lua` 的 `isKobo()` 判断
- 验收：UI 渲染 + 触控翻页生效，EPD 刷新质量可接受

### M2 — weread 插件：① 读书 + ② 笔记同步 + ③ 时长（一次性）

- 安装 `weread.koplugin`（要求 KOReader 2026.03+），手机端先开 API Key（我 → 设置 → 微信读书 Skill），设备侧微信扫码登录
- 实测：书架列表 → 下载书籍 → 打开阅读 → 进度回传（手机 weread 可见）
- 实测笔记同步范围：下载官方笔记 ✅ 预期支持；**本地划线/想法回传需抓包确认**（插件能力未知项）
- ③ 时长：直接开「阅读时间上报」开关（`read_report.lua` 走 `POST /web/book/read`，默认 30s 间隔）→ 手机端时长累计可见增长
- 验收：①②③ 三项在手机上均可见

### M3 — 固化与交付

- 启动方式固化（开机自启脚本 / WiFi 传输模式启动，避免影响原厂功能）
- 部署到 overlay 可写层（系统分区已备份可回滚）
- 文档：安装步骤、回滚步骤、功能清单

## 4. 风险表

| 风险 | 影响 | 对策 |
|---|---|---|
| ~~EGLIBC 2.13 太老，跑不起来~~ | — | ✅ **已解除**：实测官方构建最高只需 2.12；镜像实证 `libc-2.13.so`（2026-10-16-koreader-feasibility-static.md §1） |
| ~~fb 刷新走不通~~ | — | ✅ **已解除**：镜像实证为全志 `sunxi/disp2` + 自研 eink 波形控制，与 Kobo 同框架（镜像实证 §四） |
| sunxi ioctl 号与 Kobo 不一致 | 需改一行判断 | 实测 ioctl；改 `framebuffer_sunxi.lua` 的 `isKobo()` 分支 |
| 分辨率 1404×1872 适配 | UI 显示 | KOReader 自定义分辨率支持成熟 |
| 插件不支持本地划线回传 | ② 部分缺失 | M2 抓包确认；若无则笔记同步只覆盖官方侧 |
| 登录需手机配合（扫码 + API Key） | M2 无法开始 | 手机端先开 API Key；此为插件硬前提 |

## 5. 当前状态

- **M0（调研）✅ 完成**：硬件清单、Android 可行性否决依据、fb/网络探测（本 spec §2）
- **M1 🔄 进行中（静态部分 ✅）**：
  - glibc 兼容性 ✅ 已验证 PASS（`build/check-koreader-glibc.sh`）
  - ②③ 已确认由 `weread.koplugin` 内置，**原 M3「自研时长心跳」已取消**
  - ⏳ 阻塞：设备离线，fb 刷新路径与「KOReader设置」入口需真机确认
- **详见** [2026-10-16-koreader-feasibility-static.md](2026-10-16-koreader-feasibility-static.md)
