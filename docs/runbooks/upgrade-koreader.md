# Runbook：升上游 KOReader 基线

> 触发：**上游 KOReader 出了新 release**，而我们钉的版本落后了。
> 当前钉的版本见 `build/r7s/baselines.tsv`（唯一真源）。
>
> 机械部分由 `python3 tools/r7s_update.py koreader-upgrade` 执行；
> 人必须做的部分（合并、装机、重启、人眼验收）在本文件里。

## 0. 先确认是不是真的落后

```bash
python3 tools/r7s_update.py gates --only baseline
```

`koreader` 那行：

| 输出 | 含义 | 下一步 |
|---|---|---|
| `[OK]` | 已是最新 | 停 |
| `[BEHIND]` | 上游有更新的 release | 继续本流程 |
| `[?]` | 查不到（没网 / `gh` 不在 PATH） | 修网络或 PATH |

⚠️ **只有 release 资产才算数。** 上游有时先打 tag、后放资产；那种 tag
`releases/latest` 里查不到资产 ⇒ 不构成「落后」，等资产放出来再说。

## 1. 查新版本、核对资产摘要（不改任何文件）

```bash
python3 tools/r7s_update.py koreader-upgrade --version 2026.08.01
```

它做三件事：
1. `gh api` 查该 tag 的 release 资产，取**官方自己报的 sha256**
   （GitHub `assets[].digest` 字段）—— 这比我们自己算的可信；
2. 解析该 tag 的 commit；
3. 打印将要写入 `build/r7s/baselines.tsv` 与 `build/r7s/make-dist.sh` 的值。

**先看一眼输出对不对**（版本号、资产名、摘要长度 64），再进下一步。

## 2. 归档上游原件（**必做，且不入公开仓**）

```bash
mkdir -p artifacts/upstream-baseline/koreader-v<版本>
# 官方包原样放进去（不要解压改过的东西）
cp build/probe/koreader-kindle-v<版本>.zip artifacts/upstream-baseline/koreader-v<版本>/
```

理由：我们对上游文件是**整文件覆盖**（`fb_sunxi.device.lua` 1698 行 vs 上游 347 行）。
没有原件快照，合并冲突时就没有「上游原话」可查。

⚠️ `artifacts/**` 在发布流水线里是**强制剔除**的（`build/r7s/publish-manifest.tsv`
的 exclude 段第一条）⇒ 原件永远不会进公开仓。

## 3. 合并移植层（这一步必须人做）

我们只覆盖上游两个文件：

| 上游文件 | 我们的版本 | 为什么 |
|---|---|---|
| `ffi/framebuffer_sunxi.lua` | `build/r7s/koreader-port/fb_sunxi.device.lua` | sunxi 显示层（ION buffer + `/dev/disp` 图层），上游只放行 `isKobo()` |
| `frontend/device.lua` | `build/r7s/koreader-port/frontend-device.lua` | 探测到 R7s 就切到本仓端口 |

做法：

```bash
# ① 解出上游原件
unzip -q -o build/probe/koreader-kindle-v<版本>.zip -d /tmp/ko-upstream-<版本>

# ② 看上游这次改了什么（我们的是覆盖，所以要看上游的改动是否触及我们依赖的接口）
diff -u /tmp/ko-upstream-<版本>/koreader/ffi/framebuffer_sunxi.lua \
        artifacts/upstream-baseline/koreader-v<旧版本>/fb_sunxi.upstream.lua

# ③ 合并进 build/r7s/koreader-port/ 的那两份
```

**合并时盯住三件事**（每一条都出过事）：

1. **ABI**：设备是 **armel 软浮点** ⇒ 只能吃 **kindle 包**。kobo 的 armhf 包
   「浮点全错且不崩」—— 这是当初选 kindle 而不是 kobo 的唯一原因。
   `build/check-koreader-glibc.sh` 会用 `file` 判 ELF 解释器，armhf 直接 FAIL。
2. **显示几何**：驱动画布是**横屏 1872×1404**，喂竖屏缓冲会被**转置**并裁掉
   468 行。端口必须保持「横屏缓冲 + `bb:setRotation(1)`」。
3. **触摸**：MT-A 协议（只有 `ABS_MT_POSITION_X/Y`），且端口必须覆盖
   `getTouchRotation` 恒返回 `DEVICE_ROTATED_UPRIGHT`（否则竖屏好使、横屏全错）。

## 4. 更新 pin（机械部分）

```bash
python3 tools/r7s_update.py koreader-upgrade --version <版本> --apply
```

它会：
- 改 `build/r7s/baselines.tsv` 的 `koreader` 行（版本 / commit / 资产名 / sha256），
  并把状态置为 `gap`（设备上还没装这一版）；
- 改 `build/r7s/make-dist.sh` 的 `KO_VERSION` 与 `SHA256_EXPECTED`；
- 重打 `build/r7s/dist/`（会下载官方包并**核对 sha256**，对不上就中止）；
- 自动跑一遍 `tools/r7s_apply_dryrun.py`。

sha256 核对不过 ⇒ **中止**，不要手工绕过（那就是「下载损坏或被替换」）。

## 5. 装机 + 重启 + 验收（**必须人在场**）

装机本身见 [`port-change-and-install.md`](port-change-and-install.md)。
验收判据（四条，前三条机器可判，第四条要人眼）：

| # | 判据 | 怎么看 | 谁能判 |
|---|---|---|---|
| 1 | telnet 2323 约 **20–30 s** 内可达 | `nc -z <IP> 2323` | 机器 |
| 2 | 网络守护健康 | `cat /user/r7s_net.status` ⇒ `healthy carrier=1 ip=... supp=1 kills=0` | 机器 |
| 3 | KOReader 起来了、原厂 UI 没抢屏 | `tail -3 /user/r7s_coldboot.log` ⇒ `qp=0 ko=1 own=koreader` | 机器 |
| 4 | **方向对、墨水屏波形可接受** | 校准图黑块在**左上角**、箭头**朝上** | **人眼** |

第 4 条不可自动验：e-ink 的残影、拖影、闪刷耗时，缓冲真值看不出来。

```bash
python3 tools/r7s_verify.py calib     # 四向各刷一次 + 自动断言缓冲几何
```

⚠️ **墨水屏清墨波形只有 `EINK_CLEAR_MODE`（0x88）能用** —— 不是 GC16，也不是
GL16（GL16 不带 PARTIAL 是**空动作**：看着白了、墨还在）。默认档是
`/user/r7s_wave_policy` = `clear`。别把它「优化」回 GC16/GL16。

## 6. 收尾

```bash
# 登记表状态从 gap 改回 ok（设备上已经装的是这一版）
# 然后
python3 tools/r7s_update.py gates
git commit -m "chore(baseline): bump KOReader to v<版本>"
python3 tools/r7s_update.py publish --build --push --repo <公开仓>
```

- `CHANGELOG.md` 加一条（用户看得见的变更）。
- `baselines.tsv` 的 `状态` 列改成 `ok`。
- 公开仓同步见 [`publish-public-repo.md`](publish-public-repo.md)。

## 回退

| 出问题 | 怎么办 |
|---|---|
| 合并后干跑不过 | **不要装机**。回到 §2 的上游原件，把两份覆盖文件回退到旧版再合并 |
| 装机后设备起不来 | `/opt/script/startqpe.bak`（原厂脚本，字节覆盖）+ `/user/r7s_net_guard.sh.bak`；重启需人在场 |
| 装机后 KOReader 起不来 | 删掉 `/user/koreader` 即可，原厂界面不受影响；`/user/r7s_last_reader` 清掉让选择器再问一次 |
| 升完发现显示不对 | **不要**动 `g2d_rota` / `update.rotate`（本固件上是死路）—— 方向问题见 `device-r7s.lua` 的 `Device:init()` 两行 |

## 相关

- 版本钉与漂移检查：`build/r7s/baselines.tsv` + `python3 tools/r7s_baseline_check.py`
- 移植调试手册：[`docs/debug/2026-10-17-koreader-porting-debug-handbook.md`](../debug/2026-10-17-koreader-porting-debug-handbook.md)
- 设备事实：[`docs/07-hardware/SPEC-device-facts.md`](../07-hardware/SPEC-device-facts.md)
- 维护流程总入口：[`docs/runbooks/README.md`](README.md)
