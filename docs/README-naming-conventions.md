# docs/ 命名规范

> 生效日期：2026-10-21（`tools/r7s_docs_rename.py` 执行之日起）
> 理由：重构前 docs 下 57 个 Markdown 里绝大多数是中文文件名，
> handoff 目录的「回家继续prompt」「会话交接」「恢复现场」完全不体现当时在做什么。

## 1. 硬规则

1. **文件名用英文**（ASCII），目录名同样用英文。
2. **文件内容用中文**——这是阅读体验问题，不要改。
3. **日期前缀表示"这件事的日期"**，不是"文档写完的日期"。
   文档描述一次调查或一次实现，就用那件事发生的日期。
4. **文件名必须能回答"这是关于什么的"**，不能是 `notes`、`draft`、`misc`、
   `会话交接`、`恢复现场` 这类无信息量的词。
5. **handoff 文件名必须体现当天正在做的工作**，不是"交接"这个动作。

## 2. 命名模板

### 2.1 调查 / 测量 / 评审类（一事一文件）

```
YYYY-MM-DD-<subject-slug>.md
```

- `subject-slug` 用英文小写连字符，控制在 3–5 个词
- 例：`2026-10-19-allwinner-b300-flashing-and-rescue.md`
- 例：`2026-10-16-ftp-anon-login-and-wifi-file-service.md`

### 2.2 方案 / 规范类

```
YYYY-MM-DD-<topic>-spec.md
```

- 例：`2026-10-18-boot-sequence-wifi-takeover-spec.md`
- 长期存在的规范/计划用大写名：`PLAN-<topic>.md`、`SPEC-<topic>.md`
  （例：`plans/PLAN-frontlight-and-battery.md`）

### 2.3 评审类

```
YYYY-MM-DD-<topic>-review.md
```

- 例：`2026-10-17-kernel-rebuild-assessment-review.md`

### 2.4 runbook 类（常青流程）

```
runbooks/<topic-slug>.md
```

- **不带日期** —— runbook 是**活着的流程**，不是某一天的事件。
  日期前缀留给一次性记录（`docs/0X-*/`、`docs/plans/`、`docs/reviews/`、`docs/handoff/`）。
- 例：`runbooks/upgrade-koreader.md`、`runbooks/plugin-release.md`、
  `runbooks/publish-public-repo.md`、`runbooks/new-device-bootstrap.md`
- `runbooks/README.md` 是索引，放什么、不放什么、命名规则、以及与
  `plans/` 的分工（plan = 要做什么；runbook = 怎么做）。

### 2.5 踩坑类（常青总账）

```
docs/traps-and-pitfalls.md
```

- **不带日期、只有一份** —— 踩坑总账是**活的清单**，踩一条追加一条。
  事件级的一次性记录仍然进 `docs/handoff/`（那里放「那天发生了什么」）。
- 例：条目 ID `T-01`、`T-02`…，每条固定五段：
  **现象 → 根因 → 判据 → 处置 → 证据**（+ 首记日期）。
- **已别处成文的坑只留指路**，不复制正文，避免两份文档打架。
- 与 `runbooks/` 的分工：runbook = 怎么做（流程）；traps = 什么会咬人（现象与判据）。

### 2.6 handoff（关键：体现当天在做什么）

```
YYYY-MM-DD-<the-work-in-progress>.md
```

✅ 好的：
- `2026-10-21-guard-v6.3-stale-association-heal.md`
- `2026-10-20-teardown-rootcause-and-guard-v6.2.md`
- `2026-10-19-supplicant-rootcause-ld-library-path.md`
- `2026-10-18-coldboot-auto-link-establishment.md`

❌ 不要：
- `2026-10-20-teardown-rootcause-and-guard-v6.2.md`（不体现内容）
- `2026-10-17-koreader-port-first-run.md`（不体现内容）
- `2026-10-19-restore-scene-notes.md`（不体现内容）

## 3. 目录结构

目录用英文 + 两位序号，保持与原来一致：

```
docs/
  01-research/          调研
  02-device/            设备实测
  03-attack-surface/    攻击面
  04-exploit/           漏洞利用
  05-cve/               CVE 排查
  06-koreader-port/     KOReader / 微信读书改造
  07-hardware/          硬件适配（当前主战场）
  plans/                方案（要做什么：目标形态、决策点、任务分解、验收）
  runbooks/             活着的干活流程（怎么做；不带日期）
  reviews/              评审（只读审计：事实表 vs 推论）
  debug/                调试（可复用方法 + 原始证据）
    evidence/           原始证据（vendor scripts、logs）
  handoff/              每次会话的交接
```

⚠️ **2026-11-04 订正**：方案原先放在 `debug/plans/` 下 —— 那是改名工具跑完时的**现状快照**，
不是决定。`debug/` 下只有 2 个文件真算调试（调试手册 + 卡死取证），
另外 13 个是 6 份方案 + 7 份评审 ⇒ **plan 不属于 debug**。
一级目录的两条轴：**主题轴**（`01-…-07-`，按领域）+ **类型轴**（`plans/` `reviews/` `debug/` `handoff/`），
一轴一个门牌，找东西不用猜。

✅ **2026-11-09 落地**：上面这次订正当时只做了**试点**（只搬了当天的 1 篇 audit + 1 篇 plan），
6 份方案与 7 份评审仍留在 `debug/` 下 ⇒ 规范与磁盘结构长期对不上。
同日补完：6 份方案迁入 `docs/plans/`，7 份评审迁入 `docs/reviews/`（新增目录），
`docs/debug/` 只剩调试手册、取证记录与 `evidence/`。
搬迁用 `tools/r7s_docs_rename.py`（`git mv` + 全仓引用改写），
改完跑断链检查 —— 目录深度少一层，搬迁文件里的**相对链接**要手工补正。

## 4. 跨目录引用

引用别的文档时**一律用从仓库根出发的完整路径**，写在反引号里：

```sh
`docs/07-hardware/2026-10-21-guard-v6.3-stale-association-heal.md`
```

不要用相对路径（`../handoff/xxx.md`）——重命名时相对路径最容易断。

## 5. 批量重命名的做法

**不要手改**。用 `tools/r7s_docs_rename.py`：它有一张显式的映射表
（每行可审阅），用 `git mv` 保留历史，然后全仓替换引用。

```sh
python3 tools/r7s_docs_rename.py
```

改完**必须**跑两项校验：

```sh
# 1) 没有旧名残留、没有断链
python3 - <<'PY'
import os, re, subprocess
files = subprocess.run(["git","ls-files","*.md"],capture_output=True,text=True).stdout.splitlines()
LINK = re.compile(r'\[([^\]]*)\]\(([^)]+)\)')
bad = []
for f in files:
    c = open(f, encoding="utf-8").read()
    for _, t in LINK.findall(c):
        if t.startswith(("http","#")): continue
        p = t.split("#")[0]
        if p and not os.path.exists(os.path.normpath(os.path.join(os.path.dirname(f), p))):
            bad.append((f, t))
print("broken:", bad or "none")
PY

# 2) 改过的脚本要过语法自检（guard: sh -n + 53 项离线自检）
sh -n build/r7s/r7s_net_guard.sh
sh tools/r7s_guard_check.sh
```

⚠️ **批量替换会误伤**：如果某个新文件名是另一个旧文件名的子串
（比如 `SPEC.md` → `SPEC-frontlight-and-battery.md`，而别的文件叫 `...-spec.md`），
朴素替换会把后者也改掉。**替换完一定要做断链检查**，不要只看"替换成功"。
