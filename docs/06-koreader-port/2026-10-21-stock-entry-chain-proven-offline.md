# 原厂 KOReader 入口链：离线完全实证（2026-10-21）

> 状态：**离线破案，不需要设备在线**。用 `artifacts/images/p5_rootfs.bin`（出厂 rootfs）
> 把 `docs/06-koreader-port/2026-10-20-koreader-entry-in-stock-os.md` §6 里的
> **E1 / E2 两个判定实验**一次性做完，并且**结论比原来乐观**。
>
> 复现方式（macOS，无需设备）：
>
> ```bash
> export PATH=/opt/homebrew/opt/e2fsprogs/sbin:$PATH
> IMG=artifacts/images/p5_rootfs.bin
> debugfs -R "ls -l /opt_orig/image/opt/Qtopia/plugins/application" $IMG
> debugfs -R "cat /opt_orig/script/koreader.sh" $IMG
> debugfs -R "dump /opt_orig/image/opt/Qtopia/plugins/application/libkoreader.so.1.0.0 /tmp/" $IMG
> strings /tmp/libkoreader.so.1.0.0 | grep -i koreader
> ```

---

## 0. 一句话结论

**原厂自带一条完整的、我们几乎不用改代码的「Qtopia → KOReader」入口链**，
它由**三个厂商文件**串成：

```
libkoreader.so  ──QProcess::start()──▶  /opt/script/koreader.sh  ──▶  luajit reader.lua
     ▲
     │ 被 bookreader（Qtopia 的书架/阅读器）通过 libeinkkoreader.so 载入
     │
     └─ 入口的"钥匙"：/user/koreader.img 存在 ⇒ 入口可见
```

**我们只要做两件事**：
1. 把 `/user/koreader.img` 这个 payload 换成**可用的 KOReader**（或让 `koreader.sh` 指向我们已装好的 `/user/koreader`）；
2. 让 `koreader.sh` 的参数契约（`"$*"` 必须是存在的文件路径）成立。

**不用改任何 Qtopia 二进制，不用自己画图标，不用自己写入口。**

---

## 1. 三段链条逐段实证

### 1.1 第一段：`bookreader` 里有一个 `needKoreader` 开关

从镜像里 dump 出 `bookreader`（319 916 B，厂商 ELF）：

```
$ strings -n 5 bookreader | grep -i koreader
libeinkkoreader.so.1
_ZN8koreader8KoreaderC1Ev
needKoreader
/user/cmsrm.pdf
```

- `libeinkkoreader.so.1`：**Qtopia 的 KOReader widget**（注意：与开源 KOReader 只是撞名）。
- `needKoreader`：**一个布尔开关**，决定 `bookreader` 打开 PDF/epub 时走哪个 widget。

⚠️ 这正是 `docs/06-koreader-port/2026-10-16-partition-image-koreader-entry-mystery.md`
里警告过的那个陷阱：`libeinkkoreader.so` ≠ 开源 KOReader。它是**原厂自己的 widget**，
**不是**我们要装的开源 KOReader。

### 1.2 第二段：`libkoreader.so` 用 QProcess 拉起 `/opt/script/koreader.sh`

`libkoreader.so.1.0.0`（50 540 B）的关键证据：

**字符串**：
```
/opt/script/koreader.sh          ← 被拉起的脚本
killall -KILL luajit             ← 退出时清理
readStandardOutput()
exitCode,exitStatus
finished(int,QProcess::ExitStatus)
```

**重定位表**（`objdump -R`）：
```
00013e84 R_ARM_JUMP_SLOT  _ZN8QProcess5startERK7QStringRK11QStringList6QFlagsIN9QIODevice12OpenModeFlagEE
00013e70 R_ARM_JUMP_SLOT  _ZN8QProcessC1EP7QObject
00013e0c R_ARM_JUMP_SLOT  _ZN8QProcess21readAllStandardOutputEv
00013ee0 R_ARM_JUMP_SLOT  _ZN10MainWidget8finishedEiN8QProcess10ExitStatusEv
```

⇒ **确证机制**：`QProcess::start("/opt/script/koreader.sh", {文件路径})`，
并监听 `finished()` / `readStandardOutput()` 拿退出码。

### 1.3 第三段：原厂 `koreader.sh` 全文（2089 B，出厂就在镜像里）

```
mountpoint="/home/mountpoint"
doExit() { ... umount -l ${mountpoint}; losetup -d ...; exit; }
ret=0
isoFile="/user/koreader.img"
trap doExit INT TERM
if [ ! -x ${mountpoint}"/luajit" ]; then
    mkdir -p ${mountpoint}
    mount ${isoFile} ${mountpoint}          # ← loop 挂载 payload
    ...
fi
cd ${mountpoint}
export HOME=/user/
...
export LD_PRELOAD=${mountpoint}"/tcmalloc/libtcmalloc_minimal.so"
export LD_LIBRARY_PATH=${mountpoint}"/common"
if [ !-f "$*" ]; then doExit; fi            # ← 参数必须是存在的文件！
md5=`md5sum /tmp/formd5 | ...`
ln_file="/home/koreader/"${md5}"."${file_type}
ln -sf "$*" ${ln_file}
./luajit -Omaxtrace=100 reader.lua ${ln_file}
doExit
```

**三条硬契约**（这是我们要适配的全部）：

| # | 契约 | 我们的影响 |
|---|---|---|
| C1 | payload 是 **`/user/koreader.img`**，被 loop 挂到 `/home/mountpoint` | 我们已有的是**目录** `/user/koreader`，不是 img ⇒ 要么造 img，要么改脚本跳过挂载 |
| C2 | **参数必须是已存在的文件**（`if [ !-f "$*" ]; then doExit; fi`） | 只传路径不传文件 ⇒ 原厂脚本会**静默退出** |
| C3 | 启动命令固定 `./luajit -Omaxtrace=100 reader.lua <ln_file>` | 我们自己的 `koreader-launch.sh` 已有等价物，但多了 grab 开关与 ko-watch 接线 ⇒ **应该让原厂脚本转调我们那份** |

---

## 2. E1：launcher 是不是数据驱动的？—— **是，完全是**

原问题（`2026-10-20-koreader-entry-in-stock-os.md` §3 路径 A）问的是
"桌面图标是否由配置驱动，还是硬编码在 `quicklauncher` 二进制里"。

**答案：是数据驱动的。** 三条独立证据：

### 2.1 配置文件就是 launcher 的页面定义

`/opt_orig/image/opt/Qtopia/etc/zlsapplnk.conf`（出厂即有）：

```ini
[Settings]
type=page
apps=synchronizersetting,upan,remotemanager,pushbookreciever,networksetting,autopoweroff,autolockscreen,systeminfo,SettingMore

[desktop]
type=page
apps=recent,library,networkbooklist,musicview

[Tools]
type=page
apps=xxsrecord,calendar,dictionaryapp

[LauncherPage]
pages=desktop,
```

⇒ **桌面（`[desktop]` 页）的条目就是 `apps=` 里的名字列表**。
新增一个图标 = 在 `apps=` 里加一个名字。

### 2.2 名字 → 程序 的绑定也是数据驱动的

`/opt_orig/image/opt/Qtopia/bin/create_quicklauncher.sh`（出厂即有，181 B）：

```sh
#!/bin/sh
for i in ../plugins/application/lib*.so; do
    name=`echo $i | sed "s/.*lib\(.*\).so/\1/g"`
    echo ln -s quicklauncher $name
    ln -s quicklauncher $name
done
```

⇒ **每个插件 `lib<名字>.so` 都会得到一个同名软链 `bin/<名字>` → `quicklauncher`**。
`quicklauncher` 收到 `args=<名字>` 后，按名字加载 `lib<名字>.so` 插件。

**验证**：`bin/koreader` 确实存在，且 `Fast link dest: "quicklauncher"`；
`plugins/application/libkoreader.so` → `libkoreader.so.1.0.0`（50 540 B）；
另有 `libusekoreader.so` → `libusekoreader.so.1.0.0`（73 108 B）。

### 2.3 applnk 的字段名是完整的

`libqtzlslib.so`（462 124 B）里的字符串簇（`ZLSAppLnk` 类的 setter）：

| 字段 | setter | 含义 |
|---|---|---|
| `name` | `setName` | 显示名 |
| `args` | `setArgs` | 传给 `quicklauncher` 的参数（= 插件名） |
| `exec` | `setExecName` | **要执行的外部程序** |
| `type` | `setType` | `page` / 应用类型 |
| `MimeType` | `setMimeTypes` | 关联的文件类型 |
| `iconpath` / `filepath` | — | 图标与文件路径 |

配置路径（同一簇）：
```
/etc/zlsapplnk.conf
/etc/zlsapplnk_%1.conf          ← 按语言
/etc/zlsapplnk_en_US.conf
pics/apps/            pics/apps/default/            pics/apps/zh_CN/
_act.png
```

`exec` 这个键**在出厂配置里一次都没被用过**（我 grep 了镜像里全部 conf），
但它是 `ZLSAppLnk` 的正式字段，`execName()` 有 getter ⇒ **是可用的扩展点**。

---

## 3. E2：`usekoreader` 插件是怎么工作的？—— **它就是那个"设置"里的开关**

`libusekoreader.so.1.0.0`（73 108 B）的全部非符号字符串：

```
/etc/dangdangv5.conf          ← 读 imgurl / md5url
/user/koreader.img            ← payload
/user/.koreader.md5
/user/upgrade.img
/user/.upgrade.md5
imgurl   md5url
killall wget
 --user=terminal --password=gwunetgw        ← 厂商 FTP 账号（公开在二进制里）
 -O
DownloadTask   cmd

Download/Update koreader img sucesss / failure
Use koreader open pdf format file          ← 两个开关
Use koreader open epub format file
When turned on, you can use Koreader to open PDF and epub format files.
You can use Koreader after downloading
```

⇒ **它的职责**：
1. 从 `/etc/dangdangv5.conf` 读 `imgurl` / `md5url`，
   用厂商 FTP（`--user=terminal --password=gwunetgw`）下载 KOReader 的 img 与 md5；
2. 存成 `/user/koreader.img` + `/user/.koreader.md5`；
3. 提供两个开关：**"用 KOReader 打开 PDF"** / **"用 KOReader 打开 epub"**；
4. 两者都依赖 payload 已下载（"You can use Koreader after downloading"）。

**这就是"入口不可见"的真正原因**，比原来"payload 未投放"更精确：

> **不是原厂没做入口，而是（a）payload 要先从厂商服务器下载，
> 而（b）下载成功后还需要用户在"设置"里把 PDF/epub 两个开关打开。**
> 这两步都没做 ⇒ 用户永远看不到 KOReader 入口。

⇒ **我们不需要下载厂商的 img**（那服务器多半早没了，且是 2019 年的 armel 包）。
我们只需要让 `/opt/script/koreader.sh`（或我们自己的启动器）能工作。

---

## 4. 因此，最省事的落地路线（重新排序）

原文档的四条候选里，**C（修 `koreader.sh`）从"补件"升格为"主件"**，
因为它现在是**唯一一条我们已完全掌握全部契约的路**。

| 优先级 | 动作 | 为什么 |
|---|---|---|
| **1** | **改 `/opt/script/koreader.sh`**：跳过 loop 挂载，直接 `exec /user/koreader/koreader-launch.sh "$@"` | 我们已经装好了可用的 KOReader（armel 软浮点 kindle 包 + `frontend/device/r7s/` 端口）。原厂脚本的三条契约里，C1（img）我们不满足、C3（启动命令）我们已有更好的实现 ⇒ **直接改脚本最省**。改动落在 `/opt` overlay（可回滚） |
| **2** | **开机选择器**（已就绪的 `r7s-chooser.lua` + wrapper 分支） | 满足"开机选 reader、记住上次选择"。见 §6 |
| **3** | **Qtopia 内入口** | 现在有了明确目标：**在 `zlsapplnk.conf` 里加一条**，指向我们自己的脚本。但要先验清 `exec` 字段的语义与 `args` 的关系（见 §5 未决项） |

---

## 5. 未决项（必须上真机验，不能猜）

| # | 未决 | 为什么离线定不了 | 怎么验 |
|---|---|---|---|
| U1 | `exec` 字段的**准确语义**：是"程序的绝对路径"还是"相对 `bin/` 的名字"？走 `execv` 还是 `system`（决定能不能直接指向**脚本**）？ | **已缩小一半**（见 §5.1）：`exec` 确定是"真的拉起进程"，不再是插件名；剩"路径形态"与"execv/system"两个子问题 | 在 `zlsapplnk.conf` 加一条实验项，`exec` 直接指向 `/user/koreader/r7s-ko-entry.sh`：能起来 ⇒ 走 shell（脚本可直用）；`ENOEXEC` ⇒ 走 `execv`，需指向 ELF 或 `/bin/sh -c` |
| U2 | 桌面图标的**图标文件**从哪来（`pics/apps/default/`、`pics/apps/zh_CN/`、`_act.png`） | 需要看 `pics/` 目录结构 | `ls /opt_orig/image/opt/Qtopia/pics/apps/` |
| U3 | `zlsapplnk.conf` **在设备上是可写的吗**（`/opt` 是 ro overlay，要 remount rw） | 需要真机 | `mount -o remount,rw /opt` |
| U4 | 原厂 `koreader.sh` 的 `LD_PRELOAD=tcmalloc` 对**我们的** KOReader 有害吗 | 我们没用 tcmalloc | 改脚本时直接不设这个变量即可（我们自己的 launch 脚本已经正确） |
| U5 | `bookreader` 的 `needKoreader` 开关**存在哪、怎么改** | 它是运行期状态，多半在 `/home/Settings/...` 或插件自己的配置里 | 设备上 grep `needKoreader` / 看 `libkoreader.so` 的 setter |

---

### 5.1 U1 的前半段：`exec` 拉进程，不是插件名（离线已证）

三条证据，都不需要设备：

```
# a) ZLSAppLnk 自己没有任何起进程的能力，只是数据容器
nm -D --defined-only libqtzlslib.so | c++filt | grep ZLSAppLnk
  → 只有 setExecName/execName/getArgs/setArgs/name/type/mimeTypes/*Pixmap/isSubType
  → 没有任何 exec()/start()/run() 这类"起进程"的入口，纯 getter/setter

# b) 真正起进程的是它的宿主 libqtzlslib，而且导入了三件套
nm -D -u libqtzlslib.so | grep -E "execv|fork|system"
  → U execv@GLIBC_2.4 / U fork@GLIBC_2.4 / U system@GLIBC_2.4

# c) quicklauncher 根本不读 applnk —— 它只按 argv 加载插件
nm -D -u quicklauncher | grep -i QPlugin
  → QPluginManager::instance(QString) / QPluginManager::QPluginManager(QString, QObject*)
objdump -d -R quicklauncher | grep execName
  → 无引用
```

⇒ 点击一个 applnk 时，是 `libqtzlslib` 里 `fork` + (`execv` 或 `system`) 把
`exec` 指的东西**拉起来**；`bin/<名字>` 之所以存在，是因为
`create_quicklauncher.sh` 为每个 `lib<名字>.so` 建了同名软链指向 `quicklauncher`，
而 `quicklauncher` 再把 `argv[0]` 当插件名去 `QPluginManager` 加载 `lib<名字>.so`。

**这条对目标 3 的意义**：加一个桌面 KOReader 图标**不需要写 Qtopia 插件 `.so`**
—— 只要 `exec` 能指向我们自己的入口脚本/程序即可。剩下的唯一分叉是
`execv`（要 ELF，脚本会 `ENOEXEC`）还是 `system`（脚本直用），
而两者的验法都很便宜（U1 第三列）。

⚠️ 但**图标不等于能用**：点下去之后仍是"qpe 家族占着 fb/disp"的老问题
（见 `AGENTS.md` §0.2 与 `docs/06-koreader-port/2026-10-20-koreader-entry-in-stock-os.md`）。
图标只解决"入口可见"，不解决"让出显示 + 回程"。

---

## 6. "记住上一次选择"怎么落地（离线已可设计）

用户诉求是「开机选择 reader，记住上一次选择」。现有实现里有两个计数/标记文件，
但**它们记的是"成功/失败"，不是"选了谁"**。

**建议新增一个 `last_choice` 文件**（`/user/r7s_last_reader`，内容 `koreader` 或 `factory`）：

```
开机
  └─ 读 /user/r7s_last_reader
       ├─ 有值且有效 → **跳过选择器**，直接进那个 reader（这是"记住"）
       └─ 无值/无效 → 弹选择器；用户选定 → 写 /user/r7s_last_reader
```

⚠️ **但"记住"与"选择器"在语义上互斥**：记住 = 下次不问。
⇒ 合理的产品形态是**两者共存，用一个开关控制**：

| 开关 | 行为 |
|---|---|
| `r7s_chooser_on` 存在 **且** `r7s_last_reader` 存在 | 直接进 `r7s_last_reader` 记的那个（不问） |
| `r7s_chooser_on` 存在 **且** `r7s_last_reader` 不存在 | 弹选择器（首次），选完写盘 |
| `r7s_chooser_on` 不存在 | 直接进原厂（当前闸 2 语义，不变） |

这样"开机选一次、以后记住"和"每次开机都问"是**同一个开关的两档**，
而"随时想换"的办法是**删掉 `r7s_last_reader`**（telnet 一条命令即可）。

---

## 7. 与既有结论的关系（哪些被推翻、哪些被加强）

| 原结论 | 现在的状态 |
|---|---|
| 「原厂已留装载器（`/opt/script/koreader.sh` 挂 `/user/koreader.img`）」 | ✅ **加强**：机制、补件关系、全部契约都已实证 |
| 「入口不可见的原因是 payload 没投放」 | ⚠️ **修正**：payload 只是第一道门；**第二道门是 `libusekoreader` 里 PDF/epub 两个开关**，默认关 |
| 「桌面图标取决于 `quicklauncher` 是否数据驱动，未验」 | ✅ **已验：是数据驱动的**（`zlsapplnk.conf` + `create_quicklauncher.sh`） |
| 「候选 C（修 `koreader.sh`）只是补件，单独做没有意义」 | ⚠️ **升格**：在"我们已有可用 KOReader"的前提下，**C 单独就能成立**，且是唯一完全掌握契约的路 |
| 「真正难点是让 qpe 让出 fb/disp 并保证回程」 | ✅ **不变，且仍是真正的难点**：`QProcess::start(koreader.sh)` 意味着 **qpe 是父、KOReader 是子**，KOReader 退出后 qpe 继续 —— **这正是我们想要的回程语义**，不需要 `exec` 也不需要 SIGCONT/SIGSTOP |
| 「双 reader 常驻内存 33.3%，内存不是否决项」 | ✅ 不变 |
| 「原厂 `libeinkkoreader.so` 与开源 KOReader 只是撞名」 | ✅ **再次实证**：真正的入口在 `libkoreader.so`（QProcess 拉起脚本），`libeinkkoreader.so` 是 widget |

---

## 8. 为什么这条路可能比"开机选择器"更值得先做

**因为它是原厂已经支持的形态**，风险面小得多：

| 维度 | 开机选择器（我们的） | 原厂入口链（本文） |
|---|---|---|
| 要改的东西 | `/opt/script/startqpe`（**引导链**，改错=设备失联）+ `reader.lua` | `/opt/script/koreader.sh`（**一个普通脚本**，改错只影响这一条功能） |
| 失败态 | 开机进不了任何界面 | KOReader 入口不工作，其它照旧 |
| 回退 | 要重启 | `cp` 回 `.orig` 即可 |
| 触发方式 | 开机弹框 | **在原厂里点某本书/某个开关**（用户已在用 Qtopia） |

⚠️ 但**两件事不冲突**，而且**用户诉求正好要求两个都要**：
- 「开机选 reader，记住上次选择」⇒ 选择器（已有 P0 产物）
- 「Qtopia 里有个入口能进 KOReader」⇒ 原厂入口链（本文）

⇒ **先做选择器**（用户明确要、产物已就绪），
**再做原厂入口**（本文给出完整契约），**动态切换**由"Qtopia 常驻 + SIGSTOP"承载。

---

## 9. 复现清单（离线可全部复现）

```bash
export PATH=/opt/homebrew/opt/e2fsprogs/sbin:$PATH
IMG=artifacts/images/p5_rootfs.bin

# 1) 原厂装载器
debugfs -R "cat /opt_orig/script/koreader.sh" $IMG

# 2) Qtopia 的 KOReader widget：QProcess 拉起那个脚本
debugfs -R "dump /opt_orig/image/opt/Qtopia/plugins/application/libkoreader.so.1.0.0 /tmp/" $IMG
strings -n 4 /tmp/libkoreader.so.1.0.0 | grep -iE "koreader.sh|killall"
objdump -R /tmp/libkoreader.so.1.0.0 | grep QProcess5start

# 3) bookreader 里的 needKoreader 开关
debugfs -R "dump /opt_orig/image/opt/Qtopia/bin/bookreader /tmp/" $IMG
strings -n 5 /tmp/bookreader | grep -i koreader

# 4) launcher 是数据驱动的
debugfs -R "cat /opt_orig/image/opt/Qtopia/etc/zlsapplnk.conf" $IMG
debugfs -R "cat /opt_orig/image/opt/Qtopia/bin/create_quicklauncher.sh" $IMG

# 5) applnk 字段全集
debugfs -R "dump /opt_orig/image/opt/Qtopia/lib/libqtzlslib.so.1.0.0 /tmp/" $IMG
strings -n 3 /tmp/libqtzlslib.so.1.0.0 | grep -nE "^(args|exec|name|type|MimeType|iconpath)$"

# 6) 下载器插件（解释"为什么入口看不见"）
debugfs -R "dump /opt_orig/image/opt/Qtopia/plugins/application/libusekoreader.so.1.0.0 /tmp/" $IMG
strings -n 3 /tmp/libusekoreader.so.1.0.0 | grep -E "img|Use koreader"

# 7) exec 是"拉起进程"而不是"插件名"（§5.1 三条证据）
nm -D --defined-only /tmp/libqtzlslib.so.1.0.0 | c++filt | grep ZLSAppLnk
nm -D -u /tmp/libqtzlslib.so.1.0.0 | c++filt | grep -E "execv|fork|system"
nm -D -u /tmp/quicklauncher | c++filt | grep -i QPlugin
objdump -d -R /tmp/quicklauncher | grep -c execName    # 0 引用
```
