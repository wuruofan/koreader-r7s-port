# Runbook：发布到公开仓

> 触发：端口层 / 开机脚本 / 文档改了，要让公开仓（`wuruofan/koreader-r7s-port`）
> 拿到同一份内容。
>
> 形态是 **B′′ 双轨单仓**：私有 `main` 一个字不动，公开内容是
> `publish-main` **orphan 分支**上的生成物（与 `main` 无共同祖先）
> ⇒ 公开仓历史里**没有任何私有历史**，也不需要洗历史。
>
> 公开仓**是生成物，不要手改**。要改公开仓的内容 ⇒ 改源仓 ⇒ 重新发布。

## 0. 三个仓的关系

| 仓 | 可见性 | 内容 | 谁能写 |
|---|---|---|---|
| `wuruofan/obook-r7s`（本仓，`main`） | PRIVATE | 研究档案 + 全部历史 + 敏感内容 | 本仓开发 |
| `wuruofan/koreader-r7s-port`（`publish-main`） | PRIVATE → 待翻 PUBLIC | 生成物（169 文件 / ~21 MB） | **只由发布脚本写** |
| `wuruofan/weread.koplugin` | PUBLIC | 插件 fork，OTA 通道 | 插件开发 |

## 1. 发布口径 = 白名单

`build/r7s/publish-manifest.tsv`（制表符分隔，**第一条命中的规则说了算**
⇒ **exclude 必须全部排在 include 前面**，否则宽泛的 include 会把敏感文件先捞进来）。

判据一句话：

> **公开的每一样东西，作用只能是「让这台机器的主人用上自己的机器」**；
> 作用是「对付别人的机器」或「通用攻击能力」的一律 exclude。

被强制剔除的（节选）：

| 路径 | 理由 |
|---|---|
| `artifacts/**` | 厂商固件与私有代码、原始日志、个人台账（版权 + 体积 + 隐私） |
| `docs/handoff/**` | 个人工作日志 |
| `docs/03-attack-surface/`、`docs/04-exploit/`、`docs/05-cve/` | 取证与爆破原始记录 |
| `tools/telnet/`、`tools/cve/`、`tools/ftp/`、`tools/http/`、`tools/r7s_rce/` | 通用攻击/爆破工具 |
| `build/r7s/koreader-port/fonts/FZJuZhenXinFang-R-JF.ttf` 等两款 | 方正字库：再分发需授权 |
| `build/r7s/publish-scrub.tsv` | 这张表存的是**本机真实** MAC/序列号 ⇒ 对公开仓无审计价值 |

## 2. 脱敏映射

`build/r7s/publish-scrub.tsv` —— 源串 → 替换串。发布时逐文件替换。

覆盖范围（**不只是设备自己**，也包括维护者的家庭网络拓扑）：

- 设备 MAC / 序列号 / 内网 IP / 本机路径
- 路由器 BSSID、代理 ARP MAC、家庭 SSID
- 公司热点、手机热点名、访客网名、运营商名

⚠️ 这张表**不出现在公开仓**（上面已剔除）⇒ 公开仓用**模式化**自检
（`--check-repo`）而不是靠这张表。

## 3. 三道审计（**硬闸门，不过不推**）

| # | 审计 | 查什么 |
|---|---|---|
| 1 | 白名单检查 | 有没有漏在白名单外的敏感文件 |
| 2 | 脱敏检查 | 替换后有没有**残留**敏感串 |
| 3 | 模式化检查 | 有没有长得像设备标识的串（六段十六进制 MAC 形态）、禁区目录、字体白名单、单文件体积上限 |

## 4. 发布

```bash
# ① 审计即将发布的那一份（不写盘）
python3 tools/r7s_update.py publish --dry-run
#   等价于 python3 tools/r7s_publish.py --dry-run

# ② 生成 + 推送
python3 tools/r7s_update.py publish --build --push \
    --repo git@github.com:wuruofan/koreader-r7s-port.git
```

行为：

1. 按白名单收集 → 脱敏 → 三道审计；
2. 更新 orphan 分支 `publish-main`（**与 `main` 无共同祖先**）；
3. 快进推到公开仓（远端被人改过 ⇒ 快进被拒 ⇒ 要人看一眼）。

⚠️ 冲突时**不**自动强推。要强推必须显式 `R7S_PUBLISH_FORCE=1`。

## 5. 公开仓自己也会复查

公开仓里有 CI（`.github/workflows/ci.yml`），每次 push 跑三闸：
`sh -n`（设备侧脚本语法）+ 移植干跑（`r7s_apply_dryrun.py`，**需要装 luajit**）
+ `r7s_publish.py --check-repo`（模式化自检）。

本地复现（克隆公开仓后）：

```bash
python3 tools/r7s_update.py publish --check /tmp/koreader-r7s-port
```

⚠️ `--check-repo` 审计的是**它自己所在的那个仓** ⇒ 必须在**公开仓的克隆**里跑，
在源仓里跑会直接返回「源仓不是发布仓」。

## 6. 同步清单（哪些改动要重新发布）

| 改了 | 要重新发布吗 |
|---|---|
| `build/r7s/koreader-port/**` | ✅ |
| `build/r7s/*.sh`（启动器、守护、wrapper、login） | ✅ |
| `build/r7s/manifest.tsv`、`baselines.tsv`、`make-dist.sh` | ✅ |
| `build/r7s/public/**`（README / INSTALL / CHANGELOG / CI） | ✅（落在仓库根） |
| `tools/*.py`、`tools/*.sh` | ✅ |
| `docs/07-hardware/**`、`docs/06-koreader-port/**`、白名单里的 `docs/plans/**` | ✅ |
| `artifacts/**`、`docs/handoff/**`、敏感脚本 | ❌ 根本不会进公开仓 |
| 插件 fork 的代码 | ❌ 那是另一个仓（`weread.koplugin`） |

## 7. 翻成 public（**唯一不可逆动作**）

现在公开仓还是 **PRIVATE**。翻 public 之前：

- [ ] 三道审计在**克隆的远端**上再跑一遍，全绿
- [ ] `CHANGELOG.md` 写好了
- [ ] 后门口令化在真机验过（`/user/r7s_backdoor.pass`）—— 否则新用户拿到的是
      一个**无口令的 root shell**，这在共享网络里是实打实的风险
- [ ] 用户明确点头

```bash
gh repo edit wuruofan/koreader-r7s-port --visibility public
```

⚠️ 翻 public 之后 **fork 永远是 public 且不能改** ⇒ 翻之前想清楚。

## 8. 回退

| 出问题 | 怎么办 |
|---|---|
| 推错了内容 | 改源仓 → 重新发布（orphan 分支可以被覆盖重写） |
| 远端被改过导致推不上去 | 快进被拒 ⇒ **不要** `--force`；先 `git ls-remote` 看远端到底是什么，谁改的 |
| 公开仓已经翻 public 又想收回 | GitHub **不允许**把 public 仓改回 private ⇒ 这一步不可逆 |
| 敏感内容漏出去了 | 立刻把仓改回 private（**翻 public 前做审计就是为了这个**）+ 轮换泄露的东西 |

## 相关

- 命名规范：[`docs/README-naming-conventions.md`](../README-naming-conventions.md)
- 流水线源码：`tools/r7s_publish.py`、口径表 `build/r7s/publish-manifest.tsv`、脱敏表 `build/r7s/publish-scrub.tsv`
- 维护流程总入口：[`docs/runbooks/README.md`](README.md)
