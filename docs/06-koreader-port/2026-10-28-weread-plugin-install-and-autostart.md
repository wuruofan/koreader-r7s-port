# 微信读书插件（weread.koplugin）装机 + KOReader 启动即用

> 日期：2026-10-28
> 设备：国文 R7s（MAC `<DEVICE_MAC>`），KOReader `v2026.07.1`（kindle 包，armel 软浮点）
> 目标：装上微信读书插件，并让 **KOReader 一启动就直接进微信读书书架**（而不是本地文件管理器）

---

## 0. 结论速览

| 项 | 状态 |
|---|---|
| 插件本体 | ✅ 已装机：`/user/koreader/plugins/weread.koplugin/`（v1.6.0，SHA-256 设备端校验通过） |
| 插件可加载性 | ✅ 设备上按 reader.lua 的真实初始化顺序复刻加载：`LOAD_OK=true`，`name=weread` `openBookshelf=function` `version=1.6.0` |
| 自启动补丁 | ✅ 已装机：`/user/koreader/patches/2-r7s-weread-autostart.lua` |
| 补丁武装 | ✅ 离线复刻验证：`PATCH_OK=true` `HOOKED=true` `start_with=filemanager` `DISCOVERED_weread=true` |
| 开关 | ✅ `/user/r7s_weread_autostart` 已创建（开） |
| **启动后弹出书架/扫码页** | ⚠️ **第一版有个真缺陷**：触发时刻 up≈14 s，设备 up=21 s 才拿到 IP ⇒ 弹的是「无网络」错误框而非二维码。**已修**（§2.7：先等网络再弹），设备单测通过；**待重启复验** |
| 不重启也能用 | ✅ 工具 → 微信读书 → 扫码登录（插件菜单项一直都在） |
| 扫码页能否被手机扫上 | ⏳ **必须人眼**（见 §5.2）；网络侧已验：登录端点 `HTTP 200` 返回真实 uid |

---

## 1. 插件本体

### 1.1 来源与版本

| 项 | 值 |
|---|---|
| 上游仓库 | `github.com/finlater/weread.koplugin`（作者 finlater） |
| 版本 | **v1.6.0**（tag `v1.6.0`，发布 2026-10-05） |
| 资产 | `weread.koplugin-v1.6.0.zip`（910252 字节，99 个文件） |
| SHA-256 | `647abca30fe7638d67c5c24e483409acdedaa758194f177863d1385365258d51` |

这个 digest 与 GitHub Release API 的 `digest` 字段一致，且**在 Mac 侧和设备侧各校验过一次**
（设备侧 `sha256sum` 的输出与之逐字符相同）。

> gitcode 上也有同名仓库，但那是 `gh_mirrors` 镜像。**用 GitHub 官方 Release**：只有那里有
> 可校验的 digest。镜像源的包没法证明它和上游一致。

### 1.2 为什么插件不入库

它是第三方 release 产物（约 910 KB，上游自己会更新），与 `dist/`、官方 KOReader 包同类。
仓库里留的是**安装器 + 版本号 + 校验值**，安装因此可复现、可验证，又不把仓库撑大。

- Mac 侧取件：`build/r7s/koreader-port/weread-fetch.sh`（下载 + SHA-256 + 包结构检查）
- 设备侧安装：`build/r7s/koreader-port/weread-install.sh install <zip> [KO_DIR]`
- 开关管理：同一个脚本的 `enable` / `disable` / `status` 子命令

### 1.3 loader 的硬要求（踩过才知道）

`frontend/pluginloader.lua` 的 `_discover()`：

```lua
if mode == "directory" and entry:sub(-9) == ".koplugin" then
    local mainfile  = plugin_root.."/main.lua"
    local metafile  = plugin_root.."/_meta.lua"
    local plugin_name = entry:sub(1, -10)   -- "weread.koplugin" -> "weread"
```

⇒ **目录名必须以 `.koplugin` 结尾**，且必须同时有 `main.lua` 和 `_meta.lua`。
插件名是**去掉后缀**的 `"weread"`（不是 `"weread.koplugin"`）—— 钩子里的判据要用这个。

另外 `DEFAULT_PLUGIN_PATH = "plugins"` 是**相对路径**，依赖 CWD = KOReader 安装目录，
所以落位就是 `/user/koreader/plugins/`（插件数据目录另算，见 §3.3）。

### 1.4 设备端落位

```
/user/koreader/plugins/weread.koplugin/
├── LICENSE  NOTICE  README.md
├── _meta.lua            fullname="WeRead"  version="1.6.0"
├── main.lua             返回 WeReadPlugin（is_doc_only = false）
├── fonts/  icons/  integrations/
└── weread/              lib/ ui/ （插件自带模块，require("weread.*")）
```

`_meta.lua` 里 `name` 字段已被上游弃用（loader 会告警并忽略），显示名走 `fullname`。

---

## 2. 自启动补丁

### 2.1 为什么不改 reader.lua

reader.lua 是「一坏就起不来」的那个文件（KOReader 的唯一入口）。userpatch 的爆炸半径小得多：
reader.lua 保持与厂商版逐字节一致，**删掉一个补丁文件就是完整回退**，补丁内部出错会被
userpatch 自己的 pcall 吃掉并弹一个 InfoMessage，不会带走进程。

### 2.2 为什么是 `2-` 前缀

reader.lua 只应用优先级 `0/1/2/8/9`，匹配式是 `entry:match("^" .. priority .. "%d*%-")`
⇒ 叫 `3-xxx.lua` 的补丁**永远不会被执行**（本项目已踩过，见 `2-r7s-network.lua` 的头部注释）。
`2-` = late，作用点在 reader.lua 第 199 行：此时 `Device:init()` 已完成、UIManager 已就绪，
但 App 还没起。

### 2.3 钩在哪、为什么

钩的是 `PluginLoader.createPluginInstance`：

```lua
PluginLoader:createPluginInstance(plugin, attr)   -- self=loader, plugin=插件类, attr=UI 上下文
```

- **为什么不钩 `FileManager:showFiles`**：那要在补丁里 `require("apps/filemanager/filemanager")`，
  而 reader.lua 此时还没 require 它；钩插件实例化不抢跑。
- **为什么不按上下文过滤**（2026-10-28 改）：这台 KOReader 就是拿来读微信读书的，
  书架是它的「主界面」，启动路径是什么都该落到书架上。
- **那「别把书架糊到你正在读的书上」靠什么保证**：靠 `fired` 这个**一次性开关**，
  它在钩子里**同步**置位（不是等网络时再置）。开机时书架已经开过一次；
  之后你从书架点开一本书 → ReaderUI 上下文把插件**再实例化一次** →
  此时 `fired` 已是 true ⇒ 直接返回，什么都不做。
  ⚠️ 所以「上下文过滤」从来不是那道保护，它只是顺带的副作用；
  真去掉它也不会让书架盖到你后来打开的书上。
- **书架 widget 不依赖 FileManager**：`LibraryView.show{}` 只收显示参数（mode/books/groups/…），
  不碰任何 FileManager 接口 ⇒ 从阅读上下文打开书架也是安全的。
- **为什么延后**：不是固定的 0.5 s，而是**先等网络**（见 §2.7）；网络到位前不弹，
  否则插件只会给出一个「无网络」错误框。

### 2.4 `start_with` 的处理

KOReader 的 `start_with` 只有 `filemanager/last/history/favorites/folder_shortcuts`，
**没有「启动到某个插件」这个概念**。而微信书架是盖在文件管理器之上的全屏 widget，
所以开关打开期间把 `start_with` 钉成 `filemanager`：

- 钉住之后：应用落在书架（文件管理器）界面，微信书架画在它上面 ⇒ **关掉书架就回到文件管理器**，
  而不是回到一本打开着的书。
- 另外 reader.lua:287-290 在 `quickstart_shown_version` 缺失时会把 `start_with` 强行改回
  `last` 并打开帮助文档 ⇒ 补丁在它**不存在**时补一个默认值（已有值不覆盖）。
  （本机 `quickstart_shown_version = 202607010000`，本来就在。）

> 副作用要说清楚：**开关开着期间，KOReader 设置里的「启动时打开」被固定成文件管理器。**
> 关掉开关即恢复自由选择。

### 2.5 开关

| 文件 | 含义 |
|---|---|
| `/user/r7s_weread_autostart` **存在** | 自启动开 |
| `/user/r7s_weread_autostart` 不存在 | 自启动关，KOReader 行为与原厂完全一致 |

关的时候补丁**第一行就 return**，连钩都不装 ⇒ 零开销、零行为变化。
（与项目既有的 `/user/r7s_chooser_on`、`/user/r7s_grab_input` 同一套 marker 风格。）

日志：`/user/r7s_weread_autostart.log`，每次启动一行。

```
2026-10-28 09:31:53 armed: plugin=weread delay=0.5s start_with=filemanager
```

### 2.6 失败模式（都安全）

| 情况 | 行为 |
|---|---|
| 插件没装 / 加载失败 | 没有名为 `weread` 的实例 ⇒ 钩子不触发 ⇒ KOReader 正常 |
| 开关不在 | 补丁直接 return ⇒ KOReader 正常 |
| 插件没有 `openBookshelf` | 记一行日志并放弃 ⇒ KOReader 正常 |
| `openBookshelf` 抛错 | `pcall` 兜住 ⇒ 弹一个提示，KOReader 正常 |

**这条路径里没有任何一段能阻止 KOReader 启动。**

### 2.7 必须等网络：开机时设备还没拿到 IP（2026-10-28 实测踩到）

第一次装机后整机重启，屏上弹的是 **「扫码失败，当前没有网络连接，请连接 WiFi 后重试」**
——不是插件坏了，是**触发得太早**。

冷启动探针的实测时序（`/user/r7s_coldboot.log`）：

| uptime | 状态 |
|---|---|
| 6 s | `ip=none` |
| 11 s | `w=1 fl=0x1003 cr=1 ip=none sp=1`（有载波、有 supplicant，**但没有 IP**） |
| 16 s | `ip=none` |
| **21 s** | **`ip=192.168.1.8`** ← IP 到手 |

而 KOReader 在 up≈6 s 启动、文件管理器在 up≈8 s 就绪 ⇒ 旧补丁「延后 0.5 s」在 **up≈14 s**
就调了 `openBookshelf()` ⇒ 插件自己的网络门禁判定「离线」⇒ 弹错误框，**二维码根本没出现**。

⇒ 补丁改成**先等网络再弹书架**：

1. `isNetworkConnected()`（**不阻塞**）—— 插件的这个方法映射到
   `NetworkMgr:isConnected()` → R7s 后端的 `network.is_connected()` →
   `network.status().state == "connected"`，而 `network.status()` **当且仅当有 IPv4**
   才报 `connected`（没 IP 时是 `associated`/`unknown`）⇒ 这正是「拿到 IP 了没有」的真判据。
   （`network.status_cached()` 有 2 秒 TTL，轮询间隔取 4 s ⇒ 不会读到陈旧值。）
2. 链路判据通过后，才做一次 `isNetworkOnline()`（DNS 解析，**会阻塞**）—— 只做一次。
3. 每 4 s 轮询一次，最多 25 次（100 s）。超时仍未就绪 ⇒ 照样打开书架，
   至少让用户看到书架界面和插件自己的错误，而不是白屏。

**单测（设备上，把 `UIManager.scheduleIn` 改成同步执行）**：

```
PATCH_OK=true  HOOKED=true
[weread-autostart] network ready after 4 attempt(s)
[weread-autostart] bookshelf requested
LINK_CHECKS=4  OPENED=1  OPENED_AT_LINK_CHECK=4
```

⇒ 前 3 次链路判据为假时**没有**打开；第 4 次就绪后才打开，**且只打开一次**。

---

## 3. 设备上的其它相关事实（实测）

### 3.1 网络门禁能过

插件的 `isNetworkOnline()` 依赖 `NetworkMgr:isOnline()`。在**独立 luajit 进程**里
`require("ui/network/manager")` 会失败（`gesturedetector.lua:97: attempt to index global
'G_reader_settings' (a nil value)`）——那是缺全局的**测试环境假象**，真实 KOReader 进程里
全局已经初始化。

真实进程里的路径：R7s 端口 `hasWifiToggle = yes` ⇒ `NetworkMgr:isOnline()` 落到
`canResolveHostnames()` ⇒ 解析 `dns.msftncsi.com` —— **设备上实测能解析** ⇒ 返回 true。
插件自身还有兜底：`NetworkMgr` 不可用时直接 `return true`。

### 3.2 TLS 不需要 CA

`common/ssl.so` + `common/ssl/https.lua`（LuaSec 1.3.2）在位，`cfg.verify = "none"`
⇒ **不需要额外证书**。`socket.http` 在 https scheme 下会自动切到 `ssl.https`。
（别为此去改 `/etc/ssl/certs`。）

### 3.3 数据目录

`KO_HOME` 未设 ⇒ `getDataDir()` 返回 `"."` ⇒ KOReader 数据目录就是 `/user/koreader`。
⇒ 插件的设置/SQLite 书架落在 **`/user/koreader/weread/`**（`DataStorage:getFullDataDir().."/weread"`）。
补丁目录同理是 `/user/koreader/patches/`（**不是** `data/patches`）。

### 3.4 设备已具备的东西

`unzip`（支持 `-d`）、`tar`、`gzip`、`wget`、`sha256sum`、`md5sum`、
`qrwidget.lua` + `ui/widget/qrmessage.lua`（扫码 UI）、`common/lua-ljsqlite3/init.lua`
（插件的书架库）、`NotoSansCJKsc-Regular.otf`（中文）、`language = zh_CN`。

---

## 4. 用户使用流程（必须用户用手机完成）

插件**只支持微信扫码登录**。第一次用的顺序：

1. **先在手机微信读书 App 里开通「微信读书 Skill」**
   路径：我 → 设置 → 微信读书 Skill → 获取 API Key。
   **不开通这一步，扫码会失败**，插件会明确报错：
   > No official API key was returned. This account has not enabled WeRead Skill.

2. KOReader 启动 → 直接弹微信读书的 **QR 登录页**（插件自动拉起，不需要先点菜单）。
   用手机微信扫屏上的二维码。

3. 扫完按提示输入四位验证码 ⇒ 登录成功。
   插件会顺手调 `https://weread.qq.com/api/skills/apikeyGet` 取回官方 API Key 并存下来，
   **API Key 不需要手输**。

4. 之后每次启动直接看到书架；Cookie 过期可在「账号管理 → 立即续期 Cookie」续期。

插件自带在线更新（检查更新 / 每小时自动检查，默认关闭），更新会校验 SHA-256、保留上一版备份。

---

## 5. 验证状态：机器可验 vs 必须人眼

### 5.1 已经机器验过的

| 项 | 证据 |
|---|---|
| zip 完整性 | 设备端 `sha256sum` = `647abca3…d51`（与 GitHub digest 一致） |
| 插件能被加载 | 设备上按 reader.lua 的真实顺序复刻：`LOAD_OK=true`，类字段 `name=weread` `openBookshelf=function` `launch=function` `is_doc_only=false` `version=1.6.0` |
| 插件能被 loader 发现 | `PluginLoader:loadPlugins()` 里存在 `name == "weread"` ⇒ `.koplugin` 后缀规则满足 |
| 补丁语法 | 设备自带 `luajit` `loadfile()` 通过（装前自检） |
| 补丁能武装 | 离线复刻：`PATCH_OK=true` `HOOKED=true` `start_with=filemanager` `DISCOVERED_weread=true` |
| sqlite3 可用 | 加载日志里 `ffi.findlib: sqlite3` ⇒ 插件的书架库有后端 |

> 复刻加载时必须按 reader.lua 的顺序初始化：`setupkoenv` → `luadefaults` → `luasettings`
> → `device` → `canvascontext:init(Device)` → 才 `dofile(main.lua)`。
> 少一步就会撞上 KOReader 自己的全局缺失（`G_reader_settings` / `G_defaults` / `CanvasContext:isKindle`），
> **那是测试环境的假象，不是插件的问题**。

### 5.2 必须人眼验的

- **书架 / 扫码页在墨水屏上的实际观感**（布局、二维码是否够大够黑、能否被手机扫上）。
- **扫码后能否真的进书架**（依赖网络与账号）。
- **面板刷新时的波形 / 残影**（e-ink 刷全屏的观感）。

---

## 6. 重启验证：为什么必须**整机重启**

### 6.1 telnet 手杀 KOReader 是不安全的

`/opt/script/startqpe`（我们的 wrapper，pid 1402）此刻正**阻塞在第 180 行**
`/user/koreader/koreader-launch.sh` 上（koreader-launch.sh 末尾 `exec` 成了 reader.lua，
pid 1467，父进程就是 wrapper）。所以：

> 一杀 reader.lua → wrapper 立刻往下走 → 第 248 行 `exec /opt/script/startqpe_guowen_v6`
> → **原厂 Qtopia 起来**。

而此刻 net guard 是 **`--no-qpe` 模式**（pid 1418）。按 wrapper 自己的注释：
「guard 立即接管并建链，Qtopia 之后起来会认为『这条链不是它建的』而拆掉它
（2026-10-18 掉线的总根源）」。
⇒ 让 Qtopia 在 `--no-qpe` guard 之后起来，**正是历史上让 telnet 断过 3 次的争抢**。
这不是理论风险，是本项目记录在案的失败模式。

`r7s_ko_switch.sh reload` 也是同一条路（它 `kill -9` reader.lua），同样会唤起原厂。

### 6.2 整机重启是干净的

`/user/r7s_last_reader = koreader` ⇒ 开机时 wrapper 直接进 KOReader，**Qtopia 不起来**，
guard 仍然是 `--no-qpe`，**与当前这次启动的路径逐字相同** ⇒ 不引入任何新的模式争抢。
`/user/overlay.bak.img` 在位（512 MB，2026-10-27）—— 本次改动全在 `/user`，
`/overlay`（`/opt` 的 startqpe wrapper）没动 ⇒ 旧备份仍然代表现状。

重启命令：设备 busybox 的 `/sbin/reboot`（本项目 ko-watch 用的同一条，2026-10-19 记录可用）。

### 6.3 重启后的验收清单

| # | 判据 | 怎么判 |
|---|---|---|
| 1 | 设备回来了 | `nc -z $IP 2323`（**不要用 ping**，ping 本机实测不可靠） |
| 2 | 建链时间不比基线差 | 2026-10-19 基线：up=25s 出 wlan0+supplicant，up=30s 拿到 IP；用 `/proc/uptime` 的 `up=` 秒数判 |
| 3 | 这次启动真写了日志 | `/user/r7s_boot.log`、`/user/r7s_coldboot.log` 的时间戳覆盖本次 uptime |
| 4 | 补丁武装了 | `/user/r7s_weread_autostart.log` 出现 `armed:` |
| 5 | **书架/扫码页真弹出来了** | 日志出现 `bookshelf requested`；**且屏幕上是微信读书的扫码页**（人眼） |
| 6 | 扫码后能进书架 | 人眼 |

### 6.4 实测结果（2026-10-28 15:14 那次整机重启）

| # | 判据 | 实测 |
|---|---|---|
| 1 | 设备回来了 | ✅ telnet 2323 @ `192.168.1.8`，重启后 uptime **22 s** 就已可连 |
| 2 | 建链时间不比基线差 | ✅ `r7s_coldboot.log`：**up=11 s** 出 wlan0+supplicant，**up=21 s** 拿到 IP（基线 25 s / 30 s ⇒ 更快） |
| 3 | 本次启动真写了日志 | ✅ `r7s_boot.log` 有 `15:14:15 wrapper start uptime=6.21`；`r7s_coldboot.log` 有 `probe v4 start up=6s` |
| 4 | 补丁武装了 | ✅ `r7s_weread_autostart.log`：`2026-10-28 15:14:18 armed: plugin=weread delay=0.5s start_with=filemanager` |
| 5 | 书架真被调起 | ✅ `15:14:20 bookshelf requested`；插件数据目录 `/user/koreader/weread/{cache,workers}` 随之生成 |
| 6 | 面板确实被驱动 | ✅ `ko_submit.log` 在 boot+11 s 有一笔 `xywh=873,159,126,1086` 的**竖条区域刷新**（屏 1872×1404，位置与书架/扫码对话框吻合），boot+211 s 一次全屏刷新 |
| 7 | 进程健康 | ✅ reader.lua `state=S` `wchan=poll_schedule_timeout`（在事件循环里等，不是 D 状态） |
| 8 | 登录端点通不通 | ✅ 设备上用插件同款请求（`socket.http` + `socketutil.table_sink` + 插件的 UA）打 `https://weread.qq.com/api/auth/getLoginUid` ⇒ **`CODE=200`，body `{"uid":"ae94a2df-936d-4a82-918a-482cfc40d53a"}`** |

> ⚠️ 第 5 条**只证明「书架被调起来了」，不证明「二维码画出来了」**：
> 那一版的触发时刻是 up≈14 s，设备当时还没 IP ⇒ 插件弹的是「无网络」错误框。
> 真正的二维码要等 §2.7 的「等网络」修复生效后再验。

> 第 8 条顺带记一个探针自身的坑：KOReader 的 `socket.http.request(url, body)` **第二个参数是
> POST body，不是 headers 表**；传 headers 会被 `ltn12.source.string()` 当 body 处理并炸在
> `string.len(table)` 上。要带自定义头必须用 reqt 表形式
> （`method/url/sink/headers` + `socketutil.table_sink`），跟插件 `Client:request()` 一个形状。

剩下只有**人眼**那部分：二维码在墨水屏上的实际大小/对比度、能不能被手机扫上、扫完之后
书架列表的观感。

---

## 7. 回退

```sh
# 关自启动（立刻恢复原厂行为，下一次启动生效）
rm -f /user/r7s_weread_autostart

# 卸补丁
rm -f /user/koreader/patches/2-r7s-weread-autostart.lua

# 卸插件
rm -rf /user/koreader/plugins/weread.koplugin
# 插件的数据（设置 / 书架缓存）另在 /user/koreader/weread/，要清就连它一起删
```

三步都是**删文件**，没有需要恢复的备份，也没有改过任何厂商文件。

---

## 8. 这次踩到的坑

**Lua 里的函数不能被索引。** 补丁最初写的幂等标记是
`orig_create.__r7s_weread_autostart = true`，而 `orig_create` 是个**函数值** ⇒
`attempt to index local 'orig_create' (a function value)`。

后果不是崩溃，而是 userpatch 的 pcall 把它吞成一句 InfoMessage ⇒ **补丁静默地从未武装**，
看起来「装上了但没反应」。标记必须挂在 `PluginLoader` 这张**表**上。

> 这个坑是靠**离线复刻 + 断言**抓到的（在真机重启之前）。若直接重启去试，
> 表现会是「KOReader 起来了但没弹书架」，很容易被误判成插件没装对。
