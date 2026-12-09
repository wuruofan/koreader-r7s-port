# `build/r7s/koreader-port/fonts/` — KOReader 端口的字体资产

KOReader 在设备上的字体目录 = **`/user/koreader/fonts/`**
（`frontend/fontlist.lua` 的 `fontdir = "./fonts"`，相对安装目录；
`font_settings.lua` 的 Linux 用户字体路径 `home/koreader/fonts`）。
扩展名白名单含 `ttf/ttc/cff/otf/woff/woff2`；KOReader 启动时**递归扫这个目录**重建字体缓存
⇒ **把字体文件放进这个目录 = 装进 KOReader**，`apply.sh` §1j 干的正是这件事。

## 清单（截至 2026-10-29）

| 文件 | 大小 (B) | md5 | 装机状态 |
|---|---:|---|---|
| `FangZhengShengShiKaiShuJianTi-Da-2.ttf` | 5,432,564 | `360c7f26b014c9e161f74c1be9ecdc5d` | ✅ **已装机且验过**（2026-10-28 晚：字体菜单 11 个 face 含 `FZShengShiKaiShuS-EB-GB`｜方正盛世楷书简体_大；字体缓存 36 个字体含它） |
| `FZJuZhenXinFang-R-JF.ttf` | 6,806,188 | `a385f7370051bed546843bf6d2d47cc2` | ✅ **已装机并验过**（2026-10-29 11:36 装机 md5 一致；19:42 重启后缓存重建，39 条里 FOUND） |
| `HarmonyOS_Sans_Regular.ttf` | 146,616 | `48d656ed53e13d664de5cfdc7d3c438a` | ✅ **已装机并验过**（同上） |
| `LXGWWenKaiScreen.ttf` | 19,036,974 | `a95540aab2120218f88845933366b094` | ✅ **已装机并验过**（同上） |

**装机方式（2026-10-29 实做）**：Mac 侧 `python3 -m http.server` 托管 `/tmp/ko-port/fonts/`，
设备 `wget -O /tmp/fN.ttf` 逐个下到 tmpfs，再 `cp` 进 `/user/koreader/fonts/` 并 `sync`，
**逐个 md5 复验**（`/user` 在 eMMC 上、且这台机器的 SD 卡正在刷 RTO 错误 ⇒ 必须复验，不能只看 `ls`）。
⚠️ 文件名要跟仓库里的**完全一致**（KOReader 字体缓存的键是相对路径）。

**「未装机」的判据**：2026-10-28 晚真机核过设备侧 `fonts/` 根目录**只有方正那 1 个**额外的
`.ttf`（其余 35 个字体在 `droid/ noto/ freefont/ nerdfonts/ urw/` 子目录里）⇒
另外 3 个是 10-29 才进仓库的，**之后没有再装机**。
（记录：`docs/handoff/2026-10-28-final-state-manual-weread-and-chinese-ui.md` §4.3。）

## 装机策略（2026-10-29 已定）：**4 个全装**

决策：下次标准部署把这 4 个字体**全部**装进 `$KO/fonts/`（合计 **31.4 MB**）。

⇒ `apply.sh` §1j 的 `for f in "$STAGE"/fonts/*.ttf` **正好就是这个行为，代码不用改**；
部署时把整个目录拷进暂存区即可：

```sh
mkdir -p /tmp/ko-port/fonts && cp build/r7s/koreader-port/fonts/*.ttf /tmp/ko-port/fonts/
```

### 装完要验的（只有方正验过，另 3 个是首次上设备）

1. 字体菜单里能选中 `FZJuZhenXinFang-R-JF` / `HarmonyOS_Sans_Regular` / `LXGWWenKaiScreen`；
2. 中文正文/菜单**不出豆腐块**；
3. KOReader 字体缓存（`cache/fontlist/fontinfo.dat`）里能查到这 3 个的相对路径键
   （⚠️ 它是 **zstd 压缩**的，**别 grep** —— 见下）。

### 要接受的后果（决策已知悉）

- 设备上多 **31.4 MB**（霞鹜文楷一个就 19 MB）；
- KOReader 字体缓存变大 ⇒ **启动时重建字体缓存变慢**（第一次启动最明显，之后只增量）；
- `/user` 在 **eMMC** 上（⚠️ 别把它和刷 RTO 的那张 WiFi SDIO 卡搞混，见 SPEC §13.C）。

## 为什么字体入库、中文翻译不入库

字体是**固定资产**（一个文件、字节固定、没有上游发版节奏）；
翻译是**上游发版产物**（`build/r7s/koreader-port/zh-cn-fetch.sh` 拉 `koreader.mo`）
⇒ 前者进仓库、后者不进。理由写在 `apply.sh` §1j 的注释里。

## 怎么验「某个字体进没进 KOReader」

⚠️ **别对 `fontinfo.dat` 用 grep 找字体名** —— 它是 **zstd 压缩**的
（`Persist:new{ codec = "zstd" }`）⇒ 必须解出来看，键是**相对路径**
（例：`./fonts/FangZhengShengShiKaiShuJianTi-Da-2.ttf`）。

```lua
local p = Persist:new{ path = "/user/koreader/cache/fontlist/fontinfo.dat", codec = "zstd" }
local t = p:load()
```

⇒ 详见 `docs/07-hardware/SPEC-device-facts.md` §5 第 30 条。

## ⚠️ 授权（License）：没记录，将来开源前必须先理清

- 本目录**没有**任何授权文件，仓库根目录也**没有** `LICENSE`。
- 方正两款（`FangZhengShengShiKaiShuJianTi-Da-2.ttf`、`FZJuZhenXinFang-R-JF.ttf`）是
  **方正字库的商业字体**，公开授权通常是**个人/非商业用途**；
  霞鹜文楷（`LXGWWenKaiScreen.ttf`）是 SIL OFL；HarmonyOS Sans 随附自由授权。
- **当前仓库是 private** ⇒ 暂不构成对外分发。
  但**一旦要开源 / 给他人分发**，方正这两款必须先取得授权或从仓库移除。
- 这份清单只记录**文件事实**（大小/md5/装机状态）；**授权条款未经核实**，别当结论用。
