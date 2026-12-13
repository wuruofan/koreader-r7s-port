# docs/runbooks/ — 干活流程（runbook）

> **这个目录放「怎么做」的流程。** 结论在 `docs/`，方案在 `docs/plans/`，
> 过程记录在 `notes/`。
>
> 命名：**英文小写连字符，不带日期**（这些是常青流程，不是某一天的事件）。
> 日期前缀留给 `docs/0X-*/`、`docs/plans/`、`docs/reviews/`、`docs/handoff/`。

## 为什么有它

2026-12-06 之前，三条维护流程只以散文形式躺在计划文档的「维护工作流」一节里。
散文能解释流程，但不能**执行**流程 —— 每次真做的时候，闸门清单是从记忆里重新
列的，而最容易漏的那几项（装机干跑、发布审计、台账闸门）恰好是最常被漏的。

于是有了两条腿：

| 腿 | 是什么 | 在哪 |
|---|---|---|
| **可执行的** | `tools/r7s_update.py` —— 闸门套件 + 三条流程的机械化部分 | 本目录每篇 runbook 顶部都有对应命令 |
| **可读的** | 本目录的 runbook —— 为什么这么做、哪一步必须人做、判据是什么 | 就是这些文件 |

**原则：能被机器判的，绝不写进「记得做」的清单里。**

## 索引

| Runbook | 什么时候看它 | 对应命令 |
|---|---|---|
| [`upgrade-koreader.md`](upgrade-koreader.md) | 上游 KOReader 出了新版，要升基线 | `python3 tools/r7s_update.py koreader-upgrade --version <V>` |
| [`plugin-release.md`](plugin-release.md) | 插件改了，要发一个 release（OTA 通道） | `python3 tools/r7s_update.py plugin-release --version <V>` |
| [`port-change-and-install.md`](port-change-and-install.md) | 改了端口层 / 开机脚本，要装机验收 | `python3 tools/r7s_update.py gates` |
| [`publish-public-repo.md`](publish-public-repo.md) | 要把改动同步到公开仓 | `python3 tools/r7s_update.py publish --build --push --repo <URL>` |
| [`new-device-bootstrap.md`](new-device-bootstrap.md) | **新用户从零开始**，或换了一台机器 | `python3 tools/r7s_install.py --stock --host <IP>` |
| [`device-tidy.md`](device-tidy.md) | `/user` 堆了开发期产物，要收拾又不敢乱删 | `python3 tools/r7s_install.py --host <IP> --check` |
| [`host-environment.md`](host-environment.md) | 换电脑、用 Windows 或虚拟机，不确定装机会不会卡住 | `command -v sh curl unzip shasum tar` |

## 公共前置：闸门套件

任何改动在提交之前，先跑一遍：

```bash
python3 tools/r7s_update.py gates
```

**十二道闸门**（2026-12-07）：

| 闸门 | 判什么 | 不通过意味着 |
|---|---|---|
| `shell-syntax` | 设备侧所有 `.sh` 的 `sh -n` | 解析期失败 = 开机就没有 telnet ⇒ **人只能到设备跟前** |
| `port-dryrun` | `apply.sh` 幂等回归（不碰设备） | 移植层装到设备上就不是预期的样子 |
| `baseline` | 三条基线 vs 上游 / vs 设备 / vs 脚本常量 | `gap` = 真不一致；`behind` 只是「上游走了」，不拦 |
| `baseline-test` | 基线检查器的离线单测（设备侧判据） | 设备侧的判据逻辑没人验 ⇒ 它可能一直错着 |
| `shell-test` | HTTP 后端载荷编码器的离线单测 | 厂商表单约束没验 ⇒ 拿 root 那条路会静默失败 |
| `install-test` | 一键安装器的离线单测（分类 / 打包 / 插件暂存 / 剪枝） | 装机脚本会「报告成功但实际没做」 |
| `stock-test` | **原厂机路径**（厂商 HTTP 注入 + 匿名 FTP）的离线单测，走 `tools/r7s_fake_vendor.py` 这台**假设备** | 新用户唯一那条命令（`--stock`）是坏的，而公开 CI 抓不到（没有设备、没有厂商 web server） |
| `find-test` | 设备发现机制的离线单测（型号识别 / 占位符 MAC） | 公开仓里的用户找不到自己的设备 |
| `pages-check` | GitHub Pages 站点（四件套 / front matter / 绝对 URL） | 引导页发不出去 |
| `boot-sim` | 引导链**原文**在沙箱里跑一遍 + 顺序不变量 | 改动可能把唯一生命通道（`wlan0` 上的 2323）切断 |
| `publish-audit` | 白名单 + 脱敏 + 三道发布审计 | 私有内容会漏进公开仓 |
| `progress-gate` | `PROGRESS.md` 格式 | 台账会烂掉，换机器就丢上下文 |

⚠️ 后两道在**公开仓里会自动 SKIP**（带原因）：它们要看维护者的私有输入
（脱敏表、`PROGRESS.md`）⇒ 公开仓里没有 ⇒ 「缺输入 ⇒ 干净地跳过」，
不是「崩」。

⚠️ `stock-test` 是**唯一一道会起本地端口的闸门**（假设备的 HTTP + FTP，
端口随机）⇒ 在 CI 上跑也没关系，但它**不碰真机**。

`gates` 的退出码：**0 = 没有闸门失败**（`WARN` 不拦），1 = 有闸门失败。

⚠️ `baseline` 闸门把「上游有新版」判成 `WARN` 而不是 `FAIL` —— 因为「上游动了」
是**计划内的事**（走 `upgrade-koreader.md`），而 `gap`（设备上跑的版本对不上登记表、
脚本里的常量对不上登记表）才是**我们改坏了**。两者混在一起会让闸门失去意义。

## 三条流程的关系

```
             上游 KOReader 出新版
                      │
              upgrade-koreader.md
                      │  改 baselines.tsv + make-dist.sh + 移植层
                      ▼
   插件改动 ──► plugin-release.md ──►（OTA 通道，与本仓解耦）
                      │
                      ▼
              port-change-and-install.md   ← 装机 + 重启 + 验收（**必须人在场**）
                      │
                      ▼
               publish-public-repo.md      ← 同步公开仓 + CHANGELOG
```

## 贯穿全部流程的铁律

1. **唯一的生命通道是 `wlan0` 上的 telnet 2323。** 任何让 `wlan0` 消失或 down
   的动作不可逆 —— 失联＝只能人到设备跟前物理断电（AGENTS.md §0.1）。
2. **重启必须有人在场**，且满足：白天 + 备份可查（`/user/overlay.bak.img`）
   + 用户口头同意。
3. **写设备脚本永远是「`.new` → `sh -n` → `mv` → `chmod +x`」**，
   绝不覆盖正在运行的脚本（POSIX `sh` 按字节偏移读脚本）。
4. **装机必须成对下发**：`r7s_net_guard.sh` 与 `r7s_net_rollback.sh`；
   回滚看门狗必须在「换文件 + kill 旧实例」**之后**才起。
5. **版本只有一个真源**：`build/r7s/baselines.tsv`。脚本里的常量只能是
   「读表得到的值」或「与登记表一致的兜底」，由 `baseline` 闸门守着。
6. **push / PR 要人点头**；commit message 用英文。
7. **对外内容不含**：账号、api_key、cookie、设备 MAC/序列号/内网地址、
   维护者的家庭网络拓扑。

## 相关

- 三条代码线的版本钉与漂移：[`build/r7s/baselines.tsv`](../../build/r7s/baselines.tsv)
  （唯一真源）+ `python3 tools/r7s_baseline_check.py`
- 维护工作流：本目录的 runbook（升级 / 插件发版 / 端口改动 / 发布 / 新设备从零 / 整理设备）
- 设备事实：[`docs/07-hardware/SPEC-device-facts.md`](../07-hardware/SPEC-device-facts.md)
- 装机顺序与铁律：[`build/r7s/README.md`](../../build/r7s/README.md)
- 踩坑总账：[`docs/traps-and-pitfalls.md`](../traps-and-pitfalls.md)
- 台账：`PROGRESS.md`（**只在开发仓**，是维护者的个人工作台账，不发布）
