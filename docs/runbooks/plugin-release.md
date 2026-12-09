# Runbook：插件改动与发版（OTA 通道）

> 触发：插件（`weread.koplugin`）有实质改动，要发一个 release。
> 插件是**独立仓库**，本仓只钉版本（`build/r7s/baselines.tsv` 的
> `weread-fork` / `weread-ota` 两行）。**插件源码不进本仓。**
>
> 机械部分由 `python3 tools/r7s_update.py plugin-release` 执行；
> 推 tag、推 release 仍然要人点头。

## 0. 三条线的分工（先搞清楚改的是哪条）

| 线 | 仓库 | 在设备上的角色 |
|---|---|---|
| `weread-upstream` | `finlater/weread.koplugin` | 原作者的上游；**2026-12-04 起 main 已被清空**（61 字节合规声明），release 资产还在 |
| `weread-fork` | `wuruofan/weread.koplugin`（parent = `lonelygo/weread.koplugin`） | **我们改的代码住在这里**；当前分支 `feature/ota-channel-wuruofan` |
| `weread-ota` | 同上 | 插件自更新（OTA）**指向的目标** = 我们的 fork 的 release |

⚠️ **OTA 会绕过本仓的版本钉。** 插件自带的「检查更新」抓的是
`<repository>/releases/latest`，不是我们钉的那个版本 ⇒ **钉住版本挡不住自更新**。
这就是为什么「先发我们自己的 release，OTA 才有东西可查」很重要。

## 1. 在 fork 上改代码

```bash
cd ../weread.koplugin
git checkout feature/ota-channel-wuruofan
```

改完之后，版本号写在 `_meta.lua`（`version = "X.Y.Z"`，必须是三段数字）。

⚠️ **切 kevin（lonelygo）版之前先做 N3**（2026-12-06 仍未完成）：
- 清掉闲鱼入口 `weread/ui/menu.lua:908 showClosedSourceInfo()`；
- `weread/lib/i18n.lua` 里那两条中文翻译；
- **suspend 语义 P1/P2/P3**：kevin 版的 `on_suspend()` 是**先 capture + handoff
  再停表** ⇒ 会把端口「离开即停报」的安全机制**反转** ⇒ 必须显式关掉补报。

## 2. 跑 spec（必须全绿）

```bash
bash scripts/run_lua_specs.sh
```

当前是 **100 个 spec**。任何一个红 ⇒ 停，不要发版。

## 3. 打包 + 生成校验文件

```bash
cd ~/workspace/obook-r7s
python3 tools/r7s_update.py plugin-release --version <X.Y.Z> --apply
```

它会：
1. 读 `_meta.lua` 的版本，与你给的版本**对照**（不一致直接报错）；
2. 跑 `scripts/run_lua_specs.sh`；
3. 跑 `scripts/package_release.sh` ⇒ 产出
   `dist/weread.koplugin-v<X.Y.Z>.zip`；
4. 算 sha256，写出**同名 `.sha256` 边车文件**。

### 为什么必须有两个资产

`weread/lib/updater.lua` 按**精确名字**找两个资产（`:186-194`、`:425`）：

```
weread.koplugin-v<X.Y.Z>.zip       ← 插件本体
weread.koplugin-v<X.Y.Z>.zip.sha256 ← 校验文件
```

`.sha256` 的内容格式：**第一个 token 必须是 64 位十六进制**（`updater.lua:453`
用 `^%s*([0-9a-fA-F]+)` 取，然后比 64 位长度）。`shasum -a 256` 的标准输出
（`<hash>  <文件名>`）正好符合。

少一个资产 ⇒ 设备上点「检查更新」会**下载成功但校验失败**，插件装不上。

## 4. 推 tag + 发 release（**要人点头**）

```bash
cd ../weread.koplugin
git tag v<X.Y.Z>
git push origin v<X.Y.Z>

gh release create v<X.Y.Z> \
    dist/weread.koplugin-v<X.Y.Z>.zip \
    dist/weread.koplugin-v<X.Y.Z>.zip.sha256 \
    --repo wuruofan/weread.koplugin \
    --title "v<X.Y.Z>" --notes-file <notes>
```

⚠️ **fork 不携带上游的 release 资产** —— 在我们自己的 fork 上发 release，
是 OTA 通道第一次真的有东西可查。

## 5. 更新本仓的登记表

`build/r7s/baselines.tsv`：

| 行 | 改成 |
|---|---|
| `weread-fork` | 基线标识 = `feature/ota-channel-wuruofan`（或新分支），基线 commit = 新 commit，状态 `ok` |
| `weread-ota` | 状态 `planned` → `ok`，备注写清「已发 v<X.Y.Z>」 |

```bash
python3 tools/r7s_update.py gates          # baseline 闸门复核
python3 tools/r7s_update.py status         # 看一眼三条基线
```

## 6. 装机 + 验证 OTA

设备上的插件在 `/user/koreader/plugins/weread.koplugin/`。

```bash
# 设备侧核对版本
grep version /user/koreader/plugins/weread.koplugin/_meta.lua
```

然后在 KOReader 界面里点「检查更新」：

- 期望：提示有新版本（我们那个）；
- **若提示检查失败**：多半是 fork 上还没有 release，或资产名不对 ⇒ 回 §3/§4。

⚠️ **装机路径**：插件由 `build/r7s/koreader-port/weread-install.sh` 装
（先校 SHA-256 再解包）。设备上的插件**不是**本仓的一部分 —— 本仓只管版本钉。

## 7. 回退

| 出问题 | 怎么办 |
|---|---|
| release 资产名错了 | `gh release delete v<X.Y.Z>` 再重发（**注意**：设备如果已经更新过，就要靠插件自己的回滚逻辑） |
| 版本号写错（`_meta.lua`） | 改回 → 重跑 `scripts/package_release.sh` → 删掉旧 tag/release 重发 |
| spec 红了才发现 | 别发。改代码 → 重跑 spec |
| OTA 把设备上的插件升坏了 | 设备侧重装：`weread-install.sh` 会按 `baselines.tsv` 的 pin 重新装一份干净的 |

## 相关

- 插件装机与启动即用：[`docs/06-koreader-port/2026-10-28-weread-plugin-install-and-autostart.md`](../06-koreader-port/2026-10-28-weread-plugin-install-and-autostart.md)
- 版本钉与漂移检查：`build/r7s/baselines.tsv` + `python3 tools/r7s_baseline_check.py`
- 维护流程总入口：[`docs/runbooks/README.md`](README.md)
