# R7s 踩坑记录（traps & pitfalls）

> **这份文档是干什么的**：把「现象与预期不符」的坑收在一处，**排查完当场追加一条**。
>
> **格式固定**（照抄这个顺序）：
> **现象** → **根因** → **判据**（怎么确认就是这个坑）→ **处置** → **证据**（命令 / 日志 / 提交号）。
>
> **两条规矩**：
> 1. **先记下来再往下走**。查出一个坑就当场写一条，不要只留在会话记录里 —— 下次换个人、换个会话，
>    没人会重走一遍同样的弯路。
> 2. **只写「可复现」的坑**。指不到一条可复现证据的，别写进来（见 `AGENTS.md` §0）。
>
> **与其它文档的关系**：已经在别处成文的坑，这里只留**一句话判据 + 指路**，不复制正文。
> 详情看每条的「详见」。

---

## 0. 速查表

| ID | 坑 | 一句话判据 | 层 |
|---|---|---|---|
| T-01 | 命令行过长被**静默**截断 | 输出在第 ~30 个参数处断掉，**不报错** | 设备 shell |
| T-02 | shell 回显每条命令 | 同一个标记出现两次 ⇒ 取**最后一次** | 设备 shell |
| T-03 | 重定向按**从左到右**生效 | `2>/dev/null` 必须写在 `<file` **之前** | 设备 shell |
| T-04 | busybox `dirname` 不认 `--` | 打印 busybox 用法并返回非零 | 设备 shell |
| T-05 | busybox `grep '[...]'` 当**字符类** | 打印整个文件 ⇒ **可能泄漏密钥** | 设备 shell |
| T-06 | 空闲 5 分钟自动入睡 | telnet 会话中途断掉 | 设备行为 |
| T-07 | `/user/r7s_idle_seconds` 只在首次 tick 读一次 | 改了不生效 ⇒ 要**重启** | 设备行为 |
| T-08 | 「设备吃掉了 UTF-8」是**误判** | 字节其实在，是**我们的 reader** 吃掉的 | 工具链 |
| T-09 | `wget -O` 丢掉执行位 | 换完脚本后开机走 DEGRADED 分支 | 传输 |
| T-10 | 覆盖**正在运行**的脚本 | 新旧文件被拼接执行 | 传输 |
| T-11 | pure-ftpd **禁用被动模式** | `425 Unable to open a passive connection` | 传输 |
| T-12 | pure-ftpd 下载**静默截断**且退出码 0 | 8 MB 只回来 6 MB，md5 不符 | 传输 |
| T-13 | FTP 根是 `/user`，不是 `/` | `ftp://host/tmp/x` ⇒ 550 | 传输 |
| T-14 | telnet hex 回传会**静默**截断 | 必须 md5 校验 | 传输 |
| T-15 | `nc` 读到 stdin EOF 立刻断线 | 要 `cat file; sleep N`，不能 `nc < file` | 传输 |
| T-16 | 上传文件名被 **basename 截断** | `a/b/c.txt` ⇒ 厂商只拿到 `c.txt` | 厂商注入面 |
| T-17 | 厂商 Lua `trim()` 删掉**所有**空白 | 载荷里的空格会被吃掉 | 厂商注入面 |
| T-18 | 载荷含 `&` 或反引号 ⇒ **HTTP 500** | 回包是 50x.html，error.log 有 traceback | 厂商注入面 |
| T-19 | 载荷含 `\` `%` `"` `+` 会被改写 | 厂商回包里的 name 与发出时不一致 | 厂商注入面 |
| T-20 | POSIX 里 `}` **不是**词边界 | `sh${f}2>err` 是**一个词** ⇒ 重定向目标变 `/dev/null2` | 厂商注入面 |
| T-21 | nginx worker 的 cwd 是 `/` | `$(pwd)` ⇒ `/` ⇒ 可用它造出斜杠 | 厂商注入面 |
| T-22 | `/user` **没挂** `iocharset` | 文件名**不转码**，中文按原字节落地 | 厂商注入面 |
| T-23 | 厂商未认证 root 注入**今天仍然有效** | 一行 curl 就能执行 | 厂商注入面 |
| T-24 | `start_ftpd.sh` 会改 `/user` **属主** | 顶层目录变成 `ftp:1001` | 厂商脚本 |
| T-25 | agent shell 的 PATH 不含 `/usr/local/bin` | `gh`/`luajit` command not found ⇒ **假失败** | 工具链 |
| T-26 | f-string 里的 `${IFS}` 被 Python 插值 | `NameError: name 'IFS' is not defined` | 工具链 |
| T-27 | `send_raw` 的 settle 必须 > 脚本耗时 | 设备 shell 读到 EOF 就退出，后面命令静默不跑 | 工具链 |
| T-28 | 上游资产**按前缀**匹配会选错 build | 同 release 另一个 build 的 sha256 不同 | 工具链 |
| T-29 | annotated tag 的**对象 sha** ≠ 它指向的 commit | 比对 baseline 会误判「漂移」 | 工具链 |
| T-30 | 设备上的 `/opt/script/startqpe` 可能**落后仓库** | md5 与仓库源不一致 ⇒ 仓库里的开关设备根本没有 | 流程 |
| T-31 | 后门开关**只在重启时**读一次 | 建了口令文件不生效 ⇒ 要重启 | 流程 |
| T-32 | telnetd `-l` 直接 exec 登录程序 | 连上第一行就是脚本自己打印的 `Password:` | 流程 |
| T-33 | pty 会**回显口令** | 口令明文留在屏幕与会话记录里 ⇒ 要 `stty -echo` | 流程 |
| T-34 | `/dev/pts` **已由厂商 init 挂载** | 不用我们补挂载，终端插件直接可用 | 流程 |
| T-35 | ⛔ `iwlist wlan0 scan` 会**挂死驱动** | 设备从 LAN 上消失 ⇒ 只能人到跟前断电 | 铁律 |
| T-36 | ⛔ 开机路径下不许 `reload` | KOReader 是 wrapper 的子进程 ⇒ 杀了就交棒给原厂 | 铁律 |
| T-37 | 开机路径 A 与开发手测 B **别混用** | B 的结论不能当 A 的验收 | 铁律 |
| T-38 | **发布出去的命令必须在发布树里能跑** | 在发布分支上 clone 一份，逐条跑 README 教的命令 | 流程 |
| T-39 | `git ls-files` **不列未跟踪文件** | 新建的文件静默没进公开仓（审计照样全绿） | 工具链 |
| T-40 | 设备**回显命令行** ⇒ 宽松正则会误匹配 | 「型号探针」匹配到 `proc` 而不是 `epd78a` | 工具链 |
| T-41 | 装机脚本**从不装 KOReader 本体** | 端口文件装上了，但设备上根本没有 KOReader | 工具链 |
| T-42 | 重装会删掉**词典与用户 patch** | `/user/koreader/data` 里是运行后生成的文件（8.6 MB） | 工具链 |
| T-43 | `make-dist.sh` **不是原子的** | 一次失败 ⇒ 上一份好的树没了、新的没组装出来 | 工具链 |
| T-44 | curl 下载**可能被截断而退出码是 0** | 拿到 28.6 MB / 官方 40.7 MB ⇒ sha256 自然不符 | 工具链 |
| T-45 | HTTP 服务端 **listen backlog 太小** | 设备 wget 报 `no response from server` ⇒ 文件静默不落地 | 工具链 |
| T-46 | GitHub **HTTP/2** 会死 | curl 进度条停在 0 字节 90 s + `curl: (16)` | 工具链 |
| T-47 | 每次装机都**多一批备份** | `/user/*.bak-pre*` 的个数随装机轮次线性增长 | 工具链 |
| T-48 | 设备**按 80 列折行** ⇒ 长命令变成两条 | 统计说备份成功，实际 `cp` 没跑 | 工具链 |
| T-49 | curl 的**下载可能被截断而退出码是 0** | sha256 不符，但 curl 没报错 | 工具链 |
| T-50 | 每次装机都**多一批备份**（三种写法） | `/user/*.bak*` 的个数随装机轮次增长 | 工具链 |
| T-51 | `md5sum` 的**输出形状**是解析契约 | 文件在设备上，装机却说「没落位」 | 工具链 |
| T-52 | **原厂机路径在公开 CI 里是盲区** | 公开文档教的命令，CI 里零覆盖 | 流程 |
| T-53 | 重启后「回来了」**不能只测端口** | 旧系统没退干净 ⇒ 假阳性；看 `/proc/uptime` | 流程 |
| T-54 | 「两段式兜底只起 telnetd」= **仍然失联** | telnet 是网络服务，没 `wlan0` 连不上；兜底必须同时起 guard | 铁律 |
| T-55 | 备份步骤**必须在 remount 之后** | ro 的 `/opt` 里 `cp` 静默失败 ⇒ `.bak` 是空的 | 工具链 |
| T-56 | 设备 telnetd 绑在 **IPv6 通配地址** | `/proc/net/tcp` 只有表头 ⇒ 换 `netstat -lnt` / 外部 `nc -z` | 设备行为 |
| T-57 | `ps \| grep -c` 数的是**行** | 同一分钟读出 4 和 2 ⇒ 看 pid，不看计数 | 设备行为 |
| T-58 | 「失败是良性的吗」**不能匹配错误文本** | 设备自己就会打出 `No such file or directory` ⇒ 判**设备状态** | 工具链 |
| T-59 | 恢复 `/opt/script/startqpe` 要删**可写层**那份 | 删 `/opt/...`（走 overlay）会留 whiteout，继续遮住原厂文件 | 文件系统 |

---

## 1. 设备 shell 与命令层

### T-01 命令行过长被**静默**截断

- **现象**：一条命令里列了 ~40 个路径，输出只有前 ~30 个的 md5，剩下的既没有结果也**没有报错**。
- **根因**：busybox ash 的行缓冲大约 **1000 字符**，超出的部分被丢掉，命令只执行前半截。
- **判据**：输出在某个参数处**戛然而止**，没有 shell 报错；缺的那几项看起来像「不存在」而不是「失败」。
- **处置**：每条命令控制在 **600 字符以内**；批量 md5 审计要分块（`tools/r7s_install.py` 就是这么做的）。
- **证据**：`.agents/skills/r7s-device-debug/SKILL.md`（2026-11-13 实测）。
- **首记**：2026-11-13。

### T-02 shell 回显每条命令

- **现象**：`echo "K=$(cat /file)"` 的结果里，`K=` 出现了两次，一次是命令回显，一次是真输出。
- **根因**：设备 shell 是交互式的，**执行前先回显整行命令**。
- **判据**：同一个标记出现两次 ⇒ 第一次是回显。
- **处置**：**取最后一次匹配**。更稳的写法是把值放进命令替换里（`echo "K=$(...)"`），这样回显里含 `$(` 而输出里不含。
- **证据**：`.agents/skills/r7s-device-debug/SKILL.md`（2026-12-05）。
- **首记**：2026-12-05。

### T-03 重定向按从左到右生效

- **现象**：`tr '\0' ' ' </proc/999/cmdline 2>/dev/null` 仍然打印了 `/bin/sh: can't open ...`。
- **根因**：重定向**从左到右**处理；输入重定向先失败时，错误还没被 `2>/dev/null` 吞掉。
- **判据**：错误行出现在 stderr 上 ⇒ 顺序写错了。
- **处置**：`2>/dev/null` 必须写在 `<file` **前面**；再加 `[ -r "$p" ] || continue` 兜住竞态。
- **证据**：`.agents/skills/r7s-device-debug/SKILL.md`（2026-12-05）。
- **首记**：2026-12-05。

### T-04 busybox `dirname` 不认 `--`

- **现象**：`dirname -- "$0"` 在设备上打印 busybox 用法并返回非零。
- **根因**：busybox 1.18.3 的 `dirname` 不支持 `--`。
- **判据**：设备上跑 `dirname -- x` ⇒ 用法文本。
- **处置**：设备侧一律写 `dirname "$0"`。
- **证据**：`build/r7s/koreader-launch.sh:44`。
- **首记**：2026-12-05。

### T-05 busybox `grep '[...]'` 当字符类 ⇒ 可能泄漏密钥

- **现象**：`grep -n '["enabled"]' settings/weread.lua` **打印了整个文件**。
- **根因**：busybox 的 `grep` 走 POSIX 方括号表达式，`[abc]` 表示「含 a/b/c 任意一个」。
- **判据**：本意匹配一个字符串，却打印了几百行 ⇒ 当成字符类了。
- **处置**：模式里带 `[` 就必须加 `-F`（或转义 `\[`）；**永远不要整份 dump 设置文件** ——
  `/user/koreader/settings/weread.lua` 里有 `api_key` 和登录 cookie。
- **证据**：`.agents/skills/r7s-device-debug/SKILL.md`（2026-11-02 泄漏过一次）。
- **首记**：2026-11-02。

### T-06 / T-07 空闲自动入睡的两个开关，语义不同

- **现象**：`/user/r7s_suspend` 改完立刻生效；但 `/user/r7s_idle_seconds` 改了不起作用。
- **根因**：`r7s_suspend` 是**每次 tick 都不带缓存地读**；`r7s_idle_seconds` **只在第一次 tick 读一次**。
- **判据**：改了阈值没反应 ⇒ 它是「开机读一次」型。
- **处置**：调试期间只动 `r7s_suspend`（`echo off > /user/r7s_suspend`），**收尾必须还原 `on`**；
  要改阈值就用屏上的菜单项（它会同步改内存），或重启。
- **证据**：`.agents/skills/r7s-device-debug/SKILL.md`。
- **首记**：2026-11-16。

### T-08 「设备吃掉了 UTF-8」是误判

- **现象**：设备日志里的中文不见了，看起来像设备把字节丢了。
- **根因**：**我们的 reader** 用 `decode("ascii", "ignore")` 读，丢掉了所有非 ASCII 字节。设备没丢。
- **判据**：在设备上 `echo "中文ABC" > /tmp/x` ⇒ 文件是 10 字节（UTF-8 长度对得上）。
- **处置**：reader 改 UTF-8 解码（`decode_device_output()` 已修）；**设备侧脚本仍按惯例只打 ASCII**
  （一条 ASCII 一个字节，所有回读路径都无歧义）。
- **证据**：`docs/handoff/2026-12-06-launcher-log-fixes-and-utf8-correction.md`。
- **首记**：2026-12-05（2026-12-06 订正）。

---

## 2. 传输通道层

### T-09 `wget -O` 丢掉执行位

- **现象**：换完 guard 脚本后，开机走进了 DEGRADED 分支 —— **没有 guard**。
- **根因**：`wget -O` 建的��件是 **0644**，`mv` 覆盖过去就把 `+x` 丢了；
  wrapper 的 `[ -x /user/r7s_net_guard.sh ]` 判据因此失败。
- **判据**：`ls -l` 目标文件没有 `x` 位。
- **处置**：换完可执行脚本**必须** `chmod +x`；guard 这种要**成对**下发回滚看门狗。
- **证据**：`AGENTS.md` §3.2；2026-10-26 事故。
- **首记**：2026-10-26。

### T-10 覆盖正在运行的脚本

- **现象**：`sh` 按字节偏移读脚本 ⇒ 原地替换会让运行中的 shell 接着读「新文件的后半截」。
- **判据**：行为诡异且与文件内容对不上。
- **处置**：写 `<name>.new` → `sh -n` → `mv`（原子改名）→ `chmod +x`。
- **证据**：`AGENTS.md` §3.2。
- **首记**：2026-10-26。

### T-11 pure-ftpd 禁用被动模式（今天新记）

- **现象**：Python `ftplib` 读文件直接报 `425 Unable to open a passive connection: Permission denied`。
- **根因**：厂商的 `pure-ftpd` **关掉了被动模式**（`PASV`/`EPSV` 一律 425）。
- **判据**：`ftp.set_pasv(True)`（默认）⇒ 425；改主动模式就通。
- **处置**：**所有** FTP 客户端都要 `f.set_pasv(False)`（用 `PORT`）。
  curl 侧对应 `curl -P -`。
- **证据**：`tools/r7s_shell.py` 的 `HttpBackend._ftp()`；2026-12-06 真机实测。
- **首记**：2026-12-06。

### T-12 pure-ftpd 下载会静默截断

- **现象**：8 MB 的文件只回来 6 091 736 B，**curl 退出码仍是 0**。
- **根因**：厂商 FTP 的下载路径有截断。
- **判据**：md5 与源文件不符。
- **处置**：**下载一律 md5 校验**；大文件优先走 HTTP 或 telnet hex 回传。
- **证据**：`.agents/skills/r7s-device-debug/SKILL.md`。
- **首记**：2026-10-16。

### T-13 FTP 根是 `/user`，不是 `/`

- **判据**：`ftp://host/tmp/x` ⇒ `550 No such file or directory`。
- **处置**：FTP 路径一律相对 `/user` 写。
- **证据**：同上。

### T-14 / T-15 telnet 通道的两个静默失败

- **hex 回传**必须 md5 校验（截断无提示）；**`nc` 读到 stdin EOF 会立刻断线** ⇒ 用
  `cat file; sleep N` 而不是 `nc < file`。
- **证据**：`.agents/skills/r7s-device-debug/SKILL.md`。

---

## 3. 厂商「WiFi 传书」注入面（uploadfile）

> 这一节是 2026-12-06 在真机上重新测绘的结果。厂商的注入点仍然存在（见 T-23），
> 但**载荷约束比想象的严**。全部结论来自设备上的 `onupload.lua`、`nginx.conf`
> 与逐字符对照实验，证据可复现。

### 注入链路（先看懂这个，后面的约束才好理解）

```
客户端 multipart ──► nginx upload 模块
                       │  只保留文件名的 basename
                       │  追加字段：file_name / file_content_type /
                       │            file_tmp_path / file_md5 / file_size
                       ▼
              onupload.lua（手写解析器）
                       │  从**原始 multipart 正文**里扫 " name" 标记，
                       │  用 boundary 切值
                       ▼
              mv <tmp> "/user/WiFi传书/<file_name>"     ← os.execute，root 身份
                       │  双引号里 ⇒ $(...) 会被执行
                       ▼
                       注入成功
```

### T-16 文件名被 basename 截断 ⇒ 载荷不能含 `/`

- **现象**：`filename=a/b/c.txt` ⇒ 厂商回包里的 name 是 `c.txt`；注入载荷里带 `/` 的部分**整段消失**。
- **根因**：nginx upload 模块只保留文件名的 basename。
- **判据**：回包的 `"name"` 与你发出的文件名**对不上**（少了前缀）。
- **处置**：**载荷里一个 `/` 都不能有**。要写绝对路径就用运行时造斜杠（见 T-21）。
- **证据**：2026-12-06 对照实验（`a/b/c.txt`、`x$(id)/c.txt`、`p/q/r/s.txt` 全部被截）。
- **首记**：2026-12-06。

### T-17 厂商 Lua `trim()` 删掉**所有**空白

- **现象**：`filename="a b.txt"` ⇒ 厂商回包里是 `ab.txt`（**中间的空格也没了**）。
- **根因**：`onupload.lua` 的 `trim()` 是 `string.gsub(str, "%s+", "")` —— 把**所有**空白串
  都替换成空串，不是只去首尾。
- **判据**：回包里文件名少了一段空白。
- **处置**：载荷里**不能有空格**；用 `${IFS}`（在真正执行它的 shell 里展开成空白）。
  这也解释了厂商自己的示例为什么用 `${IFS}`。
- **证据**：2026-12-06 对照实验。
- **首记**：2026-12-06。

### T-18 载荷含 `&` 或反引号 ⇒ HTTP 500

- **现象**：文件名里带 `&` ⇒ 上传返回 **500**（`50x.html`），nginx error.log 里是
  `onupload.lua:121: attempt to concatenate field 'file_name' (a nil value)`。
- **根因**：厂商那套「扫 ` name` 标记 + boundary 切值」的手写解析器被这两个字符打乱，
  `file_name` 解析不出来 ⇒ 后面 `.. nil` 直接崩。
- **判据**：500 + error.log 里那条 traceback。
- **处置**：载荷里**禁止** `&` 和反引号；命令之间的分隔用 `;`。
- **证据**：2026-12-06 对照实验（`a&b.txt` 500，`a\`b.txt` 500，其余字符 200）。
- **首记**：2026-12-06。

### T-19 载荷含 `\` `%` `"` `+` 会被改写或截断

- **现象**（2026-12-06 逐字符实测）：

  | 字符 | 厂商回包里的 name | 后果 |
  |---|---|---|
  | `\` | `a\b.txt` ⇒ `b.txt` | 吃掉一段 |
  | `%` | `a%b.txt` ⇒ `atxt` | 吃掉一段 |
  | `"` | `a"b.txt` ⇒ `a` | 在引号处截断（Lua 还把 `"` 换成 `'`） |
  | `+` | `a+b.txt` ⇒ `ab.txt` | 变成空格再被 trim 掉 |
  | 空格 | `a b.txt` ⇒ `ab.txt` | 同 T-17 |
  | `;` `'` `$` `(` `)` `{` `}` `\|` `*` `?` `#` `=` `:` `,` `[` `]` `^` `<` `>` `~` `!` `@` | **原样保留** | 可用 |

- **处置**：只用上表「原样保留」那一组；其余一律拒绝（`HttpBackend.BAD` 会拦）。
- **首记**：2026-12-06。

### T-20 POSIX 里 `}` **不是**词边界（今天最贵的一个）

- **现象**：注入返回 **HTTP 200**，命令也确实跑了，但**输出 marker 永远不出现**；
  设备侧偶尔报 `sh: syntax error: EOF in backquote substitution`。
- **根因**：在 POSIX shell 里 `}` 是普通词字符。`sh${f}2>err` 是**一个词** `sh${f}2`，
  于是重定向目标变成 `${f}2` 展开后的东西 —— 实测里表现为 `/dev/null2`（写不进去）、
  或 `${f}2`（脚本路径后面粘着个 2）。**分隔符必须是真的空白**，
  而 `${IFS}2>` 也不行：`${IFS}2` 也是一个词，展开后字段切分出空的首字段 ⇒ 目标变空。
- **判据**：
  - 注入 200、命令没报错、但 marker 缺失 ⇒ 优先怀疑重定向被吃进上一个词；
  - 在设备上把同一段命令直接跑一遍（`sh <file> </dev/null`）就能区分「载荷问题」还是「注入问题」。
- **处置**：**所有重定向都放进「暂存脚本」里**（脚本*内容*不受厂商解析限制），
  注入本身只负责「跑那个脚本」；注入里只保留 `<${S}dev${S}null`（stdin 关闭）这种
  跟在 `)` 后面的、真正有词边界的地方。
- **证据**：2026-12-06 二分实验（逐项加特征：单独 `id` 通过、加 glob 通过、
  加 `2>` 失败）；`tools/r7s_shell_test.py` 有对应断言。
- **首记**：2026-12-06。

### T-21 nginx worker 的 cwd 是 `/` ⇒ 用 `$(pwd)` 造斜杠

- **现象**：注入出来的命令里写不了绝对路径（不能有 `/`）。
- **根因**：`/proc/<nginx_pid>/cwd` ⇒ **`/`**（实测）。
- **判据**：`ls -l /proc/<nginx_pid>/cwd` ⇒ `-> /`。
- **处置**：命令里 `S=$(pwd)`，后面一律用 `${S}` 拼路径（`${S}user${S}xxx` ⇒ `/user/xxx`）。
  顺带：`$(pwd)` 之所以能写出斜杠，是因为斜杠是**运行时**产生的，不在文件名里。
- **证据**：2026-12-06 实测。
- **首记**：2026-12-06。

### T-22 `/user` 没挂 `iocharset` ⇒ 文件名不转码

- **现象**：`onupload.lua` 里有一段 GBK→UTF-8 的 iconv，但**没生效**。
- **根因**：`/proc/mounts` 里 `/user` 是 `rw,relatime,data=ordered`，**没有** `iocharset=cp936`
  ⇒ Lua 里的 `isGBK` 判定为假 ⇒ 不转码。
- **判据**：`grep /user /proc/mounts` 里没有 `iocharset`。
- **处置**：文件名按**原始字节**落地，中文（UTF-8）可以原样用；反过来，
  别指望设备会替你把 GBK 转成 UTF-8。
- **证据**：2026-12-06 实测。
- **首记**：2026-12-06。

### T-23 厂商未认证 root 注入今天仍然有效（T19 复核结论）

- **现象**：一行 curl 就能在设备上执行 root 命令。
- **根因**：厂商固件的 `onupload.lua` 没修（详见上面的链路图）。
- **判据**：
  ```bash
  curl -s -o /dev/null -w 'http=%{http_code}\n' \
    -F 'files[]=@/tmp/x;filename=x$(id).txt' http://<设备IP>/uploadfile
  ```
  ⇒ `http=200`，且 nginx error.log **没有**新 traceback。
- **处置**：**只在**自己的设备上用；用完在设备上**关掉「WiFi 传输」**（`stopfileserver.sh` + `killall pure-ftpd`）。
  ⚠ 开着的 80/21 端口 = LAN 上一个**无认证的 root 通道**。
- **证据**：2026-12-06 复核；`docs/03-attack-surface/2026-10-16-ftp-anon-login-and-wifi-file-service.md`（最初发现）。
- **首记**：2026-10-16（2026-12-06 复核）。

### T-24 `start_ftpd.sh` 会改 `/user` 顶层目录的属主

- **现象**：`/user` 顶层从 `root root` 变成 `ftp 1001`。
- **根因**：`start_ftpd.sh` 对 `/user` 顶层目录做 `chown 1001:1001`（**只改目录，不改文件**）。
- **判据**：`ls -ld /user` ⇒ `ftp 1001`。
- **处置**：知道就行；文件属主不受影响。
- **首记**：2026-12-06。

---

## 4. 工具链层（Mac 侧）

### T-25 agent shell 的 PATH 不含 `/usr/local/bin`

- **现象**：`gh`、`luajit` 报 command not found —— **不是网络不通**。
- **根因**：MCode 的 shell 环境 PATH 与交互式终端不同。
- **判据**：`command -v gh` 为空，而 `/usr/local/bin/gh` 存在。
- **处置**：命令前加 `export PATH="/usr/local/bin:$PATH"`；
  `r7s_apply_dryrun.py` 缺 luajit 会**假失败**（闸门 skip 也要如实报）。
- **证据**：2026-12-06 实测。
- **首记**：2026-12-06。

### T-26 f-string 里的 `${IFS}` 被 Python 插值

- **现象**：`NameError: name 'IFS' is not defined`。
- **根因**：f-string 里 `${IFS}` 的 `{}` 被当成 Python 的替换字段。
- **判据**：异常信息里点名 `IFS`。
- **处置**：写成 `${{IFS}}`（转义成字面量），或者干脆别用 f-string。
- **证据**：`tools/r7s_shell.py`（2026-12-06 修）。
- **首记**：2026-12-06。

### T-27 `send_raw` 的 settle 必须大于脚本自身耗时

- **现象**：一段设备脚本只执行了前半截，后面的命令**静默**没跑。
- **根因**：settle 太短 ⇒ socket 关闭 ⇒ 设备 shell 读到 EOF 就退出。
- **判据**：输出停在脚本中间，没有报错。
- **处置**：`settle = max(settle, 3.0 + len(script)/5000)`；`push_file` 里已内置这个算法。
- **证据**：`.agents/skills/r7s-device-debug/SKILL.md`。
- **首记**：2026-12-05。

### T-28 上游资产按前缀匹配会选错 build

- **现象**：要的是 `koreader-kindle-v<ver>.zip`，却匹配到了同 release 的
  `koreader-kindle-legacy-*`（另一个 build，sha256 不同）。
- **根因**：前缀匹配 + 同 release 有多个 build。
- **判据**：下载到的文件名不是你点名的那个。
- **处置**：**精确匹配** `koreader-kindle-v<ver>.zip`。
- **证据**：`tools/r7s_update.py`（2026-12-06 修）。
- **首记**：2026-12-06。

### T-29 annotated tag 的对象 sha ≠ 它指向的 commit

- **现象**：拿 baseline 里记的 sha 去 `git rev-parse`，和 tag 指向的 commit 对不上。
- **根因**：annotated tag 本身是一个对象（`git cat-file -t` 报 `tag`），它的 sha 与它指向的 commit 的 sha 是两回事。
- **判据**：`git cat-file -t <sha>` 返回 `tag` 而不是 `commit`。
- **处置**：baseline 里记 **tag 指向的 commit**；解析时对 annotated tag 多解一层。
- **证据**：`build/r7s/baselines.tsv` 表头注释（2026-12-06 订正）。
- **首记**：2026-12-06。

---

## 5. 流程与铁律

### T-30 设备上的 `/opt/script/startqpe` 可能落后仓库好几个提交

- **现象**：仓库里加的后门开关（`/user/r7s_backdoor.pass`、`/user/r7s_boot_telnet_off`）
  在设备上**毫无作用** —— 建了口令文件，telnet 照样不给口令就进 root。
- **根因**：设备上的 wrapper 是**旧版本**（md5 `1287940f…` = 提交 `dff5695`），
  比仓库落后两个提交，那两个提交才加的开关它**根本没有**。
- **判据**：`tools/r7s_baseline_check.py --device` 的 `device:boot-wrapper` 判据
  （读设备 wrapper 的 md5 与仓库源比对）。
- **处置**：**先更新 wrapper 再谈开关**；更新 `/opt/script/*` 必须
  `mount -o remount,rw /opt`、留 `.bak`、`sh -n`、最后 `remount,ro`，
  并且**改完要重启才生效**。
- **证据**：`tools/r7s_baseline_check.py` + `tools/r7s_baseline_test.py`（2026-12-06 新增）。
- **首记**：2026-12-06。

### T-31 后门开关**只在重启时**读一次

- **现象**：建好 `/user/r7s_backdoor.pass` 后，telnet 行为**一点没变**。
- **根因**：wrapper 在启动 telnetd **之前**就把 login 程序定死了，开关只在开机时读。
- **判据**：重启后行为变了。
- **处置**：建/删口令文件后**必须重启**；文档里要说清这一点，别让人以为写完就生效。
- **证据**：`build/r7s/public/README.md`、`build/r7s/public/INSTALL.md`（2026-12-06 订正）。
- **首记**：2026-12-06。

### T-32 telnetd `-l` 直接 exec 登录程序，不问用户名

- **现象**：连上 2324 之后，第一行就是脚本自己打印的 `Password:` —— **没有用户名提示**。
- **根因**：busybox 1.18.3 的 telnetd 用 `-l` 时直接 exec 登录程序，不做用户名认证。
- **判据**：连接后第一行是 `Password:`。
- **处置**：登录程序自己负责认证（口令文件 / 校验文件）。
- **证据**：`build/r7s/r7s_login.sh`（2026-12-06 真机实测）。
- **首记**：2026-12-06。

### T-33 pty 会回显口令

- **现象**：在口令提示处输入的字符**明文出现在屏幕**上，并进入会话记录。
- **根因**：telnetd 给 session 分配 pty，`read` 会回显。
- **判据**：输入口令时屏幕上出现同样的字符。
- **处置**：读之前 `stty -echo`，读完再 `stty echo`（`build/r7s/r7s_login.sh` 已修）。
- **首记**：2026-12-06。

### T-34 `/dev/pts` 已由厂商 init 挂载

- **现象**：我们在启动器里补的 devpts 挂载是**多余**的。
- **根因**：厂商 init 已经挂了 `/dev/pts`（`none /dev/pts devpts rw,relatime,mode=600,ptmxmode=000`），
  `/dev/ptmx` 也能打开 ⇒ KOReader 官方包自带的**终端插件**真机可用。
- **判据**：`/proc/mounts` 里有 devpts；`/tmp/ko.out` 里有 `Plugin loaded terminal` 且**没有**插件告警。
- **处置**：启动器**不要**再补挂载（多此一举 = 多一份可能出错的代码）；文档改成「厂商 init 已挂载」。
- **证据**：2026-12-06 真机实测。
- **首记**：2026-12-06。

### T-35 ⛔ `iwlist wlan0 scan` 会挂死驱动

- **现象**：在**已关联**状态下扫描，bcmdhd 驱动挂死 ⇒ telnet 断、ARP 里设备变 `(incomplete)`、
  从 LAN 上消失 ⇒ **只能人到设备跟前物理断电**。
- **根因**：厂商 `libwifi.so` 自己也在用 `iwlist %s scanning`，但那是在驱动没有别的占用时。
- **判据**：**不要试**。这是不可逆操作。
- **处置**：读关联状态一律用 `wpa_cli -i wlan0 status` / `list_networks`（走 supplicant 的控制 socket，不碰射频）。
  ⚠ `wpa_cli -i wlan0 scan_results` 在这台机器上返回空。
- **证据**：`AGENTS.md` §0.1（2026-10-22 代价：一次物理重启）。
- **首记**：2026-10-22。

### T-36 ⛔ 开机路径下不许 `reload`

- **现象**：`sh /user/r7s_ko_switch.sh reload` 之后 KOReader 没了、原厂 Qtopia 起来了。
- **根因**：开机路径下 KOReader 是 **wrapper 的子进程** ⇒ 杀它 = 主动交棒给原厂
  （wrapper 记 `KOReader returned rc=…, handing over to factory` ⇒ `exec` 原厂脚本）。
- **判据**：`/proc/<pid>/stat` 的 ppid：ppid=1 ⇒ B 路径（可 reload）；ppid≠1 ⇒ A 路径（**不许** reload）。
  ⚠ 判断进程何时起的用 `starttime`，**别用 pid 大小**（pid 会回收）。
- **处置**：A 路径装新版本 = 写文件 → **重启设备**。
- **证据**：`AGENTS.md` §3.4（2026-11-06 实测）。
- **首记**：2026-11-06。

### T-37 开机路径 A 与开发手测 B 别混用

- **判据**：B 的结论**不能**当 A 的验收 —— B 覆盖不到真开机路径的 20 s 超时、面板 ready 时机、
  wrapper 的 `chooser returned rc=` 记录、闸 4 连续失败计数。
- **处置**：开发期一律留在 B；B 里点击类验证**先分清目的**：
  「验事件会不会被吞」用 grab；「验按钮能不能点中」**绝对不能**另开 fd 抓（跨 fd 独占 ⇒ 自己就收不到触摸）。
- **证据**：`AGENTS.md` §3.4。
- **首记**：2026-10-19。

### T-38 发布出去的命令必须在**发布树**里能跑

- **现象**：公开仓 README 教贡献者跑 `python3 tools/r7s_update.py gates`，
  在**私有仓**里全绿，在**公开仓**里却直接抛出两个 `FileNotFoundError`。
- **根因**：发布口径把维护者的私有文件排除了（发布脱敏表里有本机 MAC/序列号、
  进度台账是个人台账）⇒ 那两道闸门在公开树里**没有输入**；
  而闸门当时只会「跑」或「跳过（工具缺失）」，没有「输入不存在 ⇒ 干净地跳过」这一档。
  同类问题还有：`r7s_update.py publish --dry-run` 同样崩；
  `r7s_verify.py calib` 在公开树里**永远找不到设备**（设备是按 MAC 找的，
  而公开仓里的 MAC 是脱敏占位符 `<DEVICE_MAC>`）。
- **判据**：把发布分支 clone 一份出来，**逐条跑 README 教的命令** ——
  「在私有仓里能跑」不等于「在公开仓里能跑」。
- **处置**：
  ① 输入不存在的闸门要**带原因地 SKIP**，不能崩；
  ② 需要「维护者私有输入」的命令要给出人话解释并指向公开树自己的替代命令；
  ③ 依赖设备发现的工具要支持显式给地址（`R7S_HOST=`），文档里写清楚；
  ④ 公开仓的 CI 至少要跑「可点的 markdown 链接不得断」这一道
  （`tools/r7s_linkcheck.py --md-only`：反引号里的纯文本路径在 GitHub 上**不是链接**，
  不该当断链）。
- **证据**：`tools/r7s_update.py` 的 `_missing()`、`tools/r7s_linkcheck.py --md-only`、
  `build/r7s/public/.github/workflows/ci.yml`（2026-12-06 在发布分支上实跑复核）。
- **首记**：2026-12-06。
- **复发记录（2026-12-07）**：换了个方向又撞上同一条 ——
  **单测里硬编码了维护者的真 MAC**（`r7s_find_test.py` 的
  「真 MAC 不是占位符」）。脱敏把那个 MAC 换成 `<DEVICE_MAC>` ⇒
  公开树里那条断言变成「占位符不是占位符」⇒ **公开 CI 直接红**。
  ⇒ 教训补一条：**单测里也不要写私有值**（要表达同一件事就写合成值，
  脱敏表碰不到它）；而且**公开树的闸门必须整套跑一遍**才算数
  （私有仓绿 ≠ 公开仓绿，T-38 的判据）。
  修法：`aa:bb:cc:dd:ee:ff`（合成 MAC）＋ 公开树重跑 11 道闸门 ⇒ 0 failed。

### T-39 `git ls-files` **不列未跟踪文件** ⇒ 新文件静默没进公开仓

- **现象**：在发布分支上 clone 一份公开树，`tools/r7s_find_test.py` **不在**里面 ——
  可它明明写好了、闸门也全绿、发布审计三道都过。
- **根因**：发布流水线的文件清单来自 `git ls-files`，它只列**已跟踪**的文件。
  新建的文件没 `git add` 之前，对发布流水线来说**根本不存在** ⇒
  审计查不到它（因为它不在发布集里），发布集少一个文件也**不会报错**。
  这不是配置疏漏，是「发布集 = git 已跟踪文件」这个定义本身的后果。
- **判据**：发布树里少了某个「我刚写好」的文件 ⇒ 先查它是不是还没 `git add`。
  判别命令：`git ls-files --others --exclude-standard`。
- **处置**：
  ① `tracked_files()` 改成 **tracked + untracked-but-not-ignored**，
  新文件也能进发布集（`tools/r7s_publish.py`）；
  ② 发布时**明确打印**哪些被发布的文件还没 `git add` ——
  提醒「不 add 也能发，但下一次从干净检出发布就会缺它们」；
  ③ 写新文件后**立刻** `git add`，别指望发布流水线兜底。
- **证据**：`tools/r7s_publish.py` 的 `tracked_files()` 与 main() 里的
  「还没 git add」提示（2026-12-06 实测：clone 出来确实缺 `r7s_find_test.py`）。
- **首记**：2026-12-06。

### T-40 设备**回显命令行** ⇒ 宽松正则会误匹配

- **现象**：想用「问设备自己的型号」来做发现，写了个宽松正则
  `([0-9a-zA-Z_-]{4,16})` 去匹配型号 —— 结果探针返回的是 **`proc`**，
  不是 `epd78a`。
- **根因**：设备 shell 是交互式的，**执行前会把整条命令回显一遍**。
  那条命令是 `cat /proc/cpuinfo | grep "system type" | cut -d" " -f3` ——
  回显里有 `proc`、`cpuinfo`、`type`、`f3`，全是「4–16 个字母数字」，
  宽松正则必然匹配到其中某一个，而且**它比真正的答案先到**。
  （同类问题见 T-02：同一个标记出现两次要取最后一次。）
- **判据**：探针返回的「型号」是命令里的某个**词**，而不是那个词之外的东西
  ⇒ 就是回显被匹配了。真答案 `epd78a` 是 `cut` 之后**独占一行**的。
- **处置**：正则必须要求答案**独占一行**：`(?m)^([0-9a-zA-Z][0-9a-zA-Z_-]{3,15})\s*$`。
  回显行里有空格、引号、`|` ⇒ 匹配不上；真答案是一行纯型号 ⇒ 匹配得上。
  这条写成了单测（`tools/r7s_find_test.py` 的「回显行不能抢跑」）。
- **证据**：`tools/r7s_find.py` 的 `telnet_model()`；2026-12-06 真机实测：
  改之前返回 `proc`，改之后 1.5 s 返回 `epd78a`。
- **首记**：2026-12-06。
- **复发记录（2026-12-07）**：同一个坑在**子串**形式上又踩了一次 ——
  `"NO_SUPERVISOR" in out`。 脚本里有 `echo NO_SUPERVISOR`，设备把脚本
  **原样回显**了出来 ⇒ 子串命中的是**回显行**，不是真实输出 ⇒ 判定
  「设备上没有守护监督者」，而监督者明明在跑（pid 1415）⇒ 装机被无理由中止。
  ⇒ 教训升级：**任何「设备回答了没有」的判定都必须行锚定**，不能只判子串。
  统一用 `tools/r7s_verify.py` 的 `has_marker()`（行锚定正则），
  单测锁在 `tools/r7s_install_test.py` 的
  `test_the_echoed_command_is_not_an_answer`。

### T-41 装机脚本**从不装 KOReader 本体** ⇒ 端口装上了但设备上没有 KOReader

- **现象**：`r7s_install.py` 的清单里有一行
  `koreader-kindle-v2026.07.1.zip → /user/koreader/`（状态 `ok`、方式 `direct`），
  但装机后设备上**没有 KOReader** —— 端口文件全装上了，`luajit` 不存在。
- **根因**：两个洞叠在一起。
  ① **官方包不在 git 里**（AGENTS.md §1：仓库只装移植层）⇒ 清单里那个 src
  在仓库中**不存在**，`repo_path()` 返回 `None` ⇒ 这一行被归进 `manual` 桶，
  `install()` 直接跳过；
  ② `make-dist.sh` **从不被调用** ⇒ 没人把官方包拉下来、解开、裁剪。
  两件事合起来 = 「一键装机」从来没装过 KOReader 本体，README 却教用户
  先手工跑 `make-dist.sh`。
- **判据**：装机后 `ls /user/koreader/luajit` 不存在；
  或清单里 `state=ok` 的行在设备上根本不存在（审计还因为它被归成 `manual` 而跳过）。
- **处置**：
  ① 清单里给这类行一个专门的桶（`tree`），装机脚本认它；
  ② `ensure_dist()`：树不存在就**自动跑 `make-dist.sh`**（它会核对 sha256）；
  ③ 树有 ~1000 个文件 ⇒ **打成一个 tar 包**推，设备端 `tar xzf`（不是 zip ——
  busybox 的 zip 不保证恢复执行位，而 `luajit`/`fbink`/`.so` 必须可执行）；
  ④ 解包到暂存目录，**成功后再换进** `/user/koreader` ⇒ 半解包不会让设备起不来；
  ⑤ 审计改为查「`luajit` 在不在」（内容随上游版本变，md5 不可作判据）。
  同样的洞还有一处：`weread-fetch.sh`（Mac 侧）从没被执行过 ⇒
  插件 zip 从来没被暂存 ⇒ `apply.sh` 一直打「no weread.koplugin-v*.zip staged」。
- **证据**：`tools/r7s_install.py` 的 `ensure_dist()` / `push_koreader_tree()` /
  `fetch_weread()`；`build/r7s/manifest.tsv` 第 10 行；
  `tools/r7s_install_test.py` 的 `TestOneClick`（2026-12-06）。
- **首记**：2026-12-06。

### T-42 重装 KOReader 会删掉**词典与用户 patch**

- **现象**：一键装机若把 `/user/koreader` 整棵树换掉，用户的**下载词典**
  （`data/dict`）、**OCR 模型**（`data/tessdata`）、**自己写的 userpatch**
  （`data/patches`）、`cr3.ini` 全部消失。
- **根因**：`/user/koreader` **不全是程序** —— 它同时是 KOReader 的
  **数据目录**（`koreader-launch.sh` 里 `DATA_DIR=$KOREADER_DIR/data`）。
  官方包自带 `data/*.css`、`data/hyph`，但 `dict/`、`tessdata/`、`patches/`、
  `cr3.ini` 是**运行后生成**的，官方包里根本没有。
  真机实测（2026-12-07）：`/user/koreader/data` 有 **8.6 MB**，绝大部分是词典。
- **判据**：`ls /user/koreader/data/` ��面有 `dict`、`tessdata`、`patches`
  或 `cr3.ini` ⇒ 这棵树里有用户数据，**不能整棵换掉**。
  （书不在树里 —— 在 `/user/书城下载`、`/user/BaiduNetDisk` —— 所以书一直是安全的。）
- **处置**：
  ① 解包改成 **就地覆盖**（`tar xzf … -C /user`）：包里的官方文件被替换，
     包外的一切原样保留；
  ② 加**版本闸门**：设备上的 `git-rev` 等于要装的那版 ⇒ 整棵跳过，什么都不做；
  ③ 单测锁死：`tools/r7s_install_test.py::test_the_tree_is_never_wiped`
  （禁止出现 `rm -rf /user/koreader` 与 `mv /user/koreader …old`）。
- **证据**：`tools/r7s_install.py` 的 `push_koreader_tree()`；
  2026-12-07 真机实测（`/user/koreader/data` 8.6 MB，含 `dict/`、`tessdata/`、
  `patches/`、`cr3.ini`）。
- **首记**：2026-12-07。

### T-43 `make-dist.sh` **不是原子的** ⇒ 一次失败就丢掉上一份好的树

- **现象**：装机报「KOReader tree missing」，而 `build/r7s/dist/koreader/`
  变成了**空目录**；`build/probe/koreader/`（解压好的上游原包）也没了。
- **根因**：旧写法是 `rm -rf "$DIST"` 然后直接 `cp -R` 过去 ——
  于是**任何一步失败**（下载被截断、ABI 校验不过、磁盘满、被 Ctrl-C）
  都会把上一份**能用的**树删掉，新的又没组装出来 ⇒ 装机脚本无树可推。
- **判据**：`build/r7s/dist/koreader/` 存在但**是空的**（或缺 `luajit`）
  ⇒ 有人在失败前跑到过 `rm -rf`。
- **处置**：改成**先在 `$DIST.staging` 里组装 → 自检产物完整 → 才换入**；
  换入时先把旧的移到 `$DIST.old`，成功后再删。
  （`make-dist.sh` 2026-12-07 改）
- **证据**：`build/r7s/make-dist.sh` 的「2. 组装」段；
  2026-12-07 实测：一次被中断的运行留下了空的 `dist/koreader/`。
- **首记**：2026-12-07。

### T-44 curl 下载**可能被截断，而退出码是 0**

- **现象**：`make-dist.sh` 报「sha256 不符（下载损坏或被替换）」，
  但**上游资产没变** —— 查 GitHub release API，官方 digest 仍是
  `1fa9cc27…`、大小 40718690 字节；本地拿到的只有 **28618752** 字节。
- **根因**：连接被对端悄悄掐断时，`curl -fL` **可能返回 0**。
  于是「退出码 0 ⇒ 下载成功」这个假设不成立 ⇒ 一个半截的 zip 被留在磁盘上，
  下一�� `make-dist.sh` 看到「文件已存在」就跳过下载，直接拿它去校验 ⇒
  摘要永远对不上。
- **判据**：本地文件大小 < 官方 `assets[].size`；或 sha256 对不上而
  `gh api` 查到的官方 digest 是对的 ⇒ **下载被截断**，不是上游被替换。
- **处置**：
  ① 校验不过时**自动删掉坏文件并重下一次**（原来只打印「删掉重下」，
     把活留给了人）；
  ② 下载加 `--retry 3`；
  ③ 失败信息里打印**实际字节数**，好和官方大小对照。
- **证据**：`build/r7s/make-dist.sh` 的第 0 段；
  2026-12-07 实测：28.6 MB vs 官方 40.7 MB，重下即通过。
- **首记**：2026-12-07。

---

### T-45 HTTP 服务端的 **listen backlog 太小** ⇒ 设备的并发下载**静默丢失**

- **现象**：一键装机报「the device did not finish the downloads within 76 s」，
  但设备上**其实已经躺着一大半文件**（实测 25 个大文件里落地了 17 个），
  缺的 8 个在 Mac 端好好的、在设备上连 `.part` 都没有。
- **根因**：`python3 -m http.server` 的监听队列是
  `socketserver.TCPServer.request_queue_size = 5`，**命令行改不了**。
  装机一次并发抓 12 个文件 ⇒ 队列溢出 ⇒ 内核把连接完成了、应用却没 accept
  ⇒ 设备的 wget 报 **`wget: no response from server`** 就退出
  ⇒ **那个文件永远不落地，等多久都没用**。
  丢了哪几个是随机的（看谁先撞上队列满），所以「重跑一次有时能过」。
- **判据**：设备上 wget 的日志里有 `no response from server`；
  或「Mac 端有、设备端没有，且设备上连 `.part` 都没有」。
  ⚠️ 装机器默认把 wget 的输出丢进 `/dev/null` ⇒ **先把日志留下来**再判。
- **处置**（三条一起，缺一不可）：
  ① 换用 `tools/r7s_httpd.py`：backlog **64**，并把每个请求打到 stderr；
  ② 并发从 12 降到 **4**；
  ③ **没落地的文件重发**（`Pusher._reissue`）—— 关键的一条：
     丢掉的文件不会自己回来，**必须再要一次**。
  单测锁在 `tools/r7s_install_test.py`（并发上限 + 存在重发路径）。
- **证据**：2026-12-07 真机实测：把 wget 的输出留下来后，24 个并发下载里
  **10 个**报 `no response from server`；改完之后 66 个文件一次全到。
- **首记**：2026-12-07。

### T-46 GitHub 的 **HTTP/2** 在这条网络上会死 ⇒ 插件下载失败

- **现象**：`weread-fetch.sh` 报
  `curl: (16) Error in the HTTP2 framing layer`，
  进度条停在 **0 字节 90 秒**，装机只能跳过插件继续。
- **根因**：GitHub 的 HTTP/2 在这条网络上握手后不再推数据；
  `curl` 默认的 `--retry` **只重试 HTTP 状态码错误**，不重试传输层错误 ⇒
  一次就判死。
- **判据**：curl 进度条 90 秒停在 0 字节 + 错误码 16；
  同一 URL 用 `--http1.1` 通常立刻就好。
- **处置**：`curl -fL --http1.1 --retry 3 --retry-all-errors --retry-delay 2`；
  并且下载到 **`.part`**、**sha256 通过后才 `mv` 到位**，
  失败重试 3 次 ⇒ 半截文件不会留在暂存目录里冒充「已下载」。
- **证据**：`build/r7s/koreader-port/weread-fetch.sh`；2026-12-07 实测：
  改之前必失败，改之后同一条命令 5 秒下完 910 KB。
- **首记**：2026-12-07。

### T-47 每跑一次装机，设备上就多一批 `*.bak-pre*`（附：剪枝**写反了**）

- **现象**：装机的备份越堆越多：维护者的设备上跑了几轮装机后
  `/user` 下已经有 **109 个** `.bak-pre*`（每个文件每轮一份）。
  加了剪枝之后更怪：**每次装机刚生成的备份，几分钟后就不见了**，
  留下的全是 11-13 的老货。
- **根因**：备份用的是**带时间戳**的名字（`*.bak-pre20261207-082405`），
  天然不会互相覆盖 ⇒ 重跑一次就多一份。
  而第一版剪枝**把方向写反了**：
  `ls -1t F.bak-pre* | sed '3,$d' | while read old; do rm -f "$old"; done`
  —— `sed '3,$d'` 是**打印**前两行（它删的是自己输出里的第 3 行起），
  下面的循环却把**读到的东西删掉** ⇒ 删掉的正是**最新的两份**。
  该删旧的要 `sed -n '3,$p'`（打印第 3 行起）。
- **判据**：剪枝跑完后 `ls -1t <file>.bak-pre*` 只剩**最新的 2 份**；
  如果剩下的是最老的两份 ⇒ 方向反了。
  另一个判据：刚装机完立刻 `ls` 能看到本轮的备份名，几分钟后再看就没了。
- **处置**：
  ① 每个文件只留**最新 2 份**（一份「这次之前」、一份「上次之前」，回退一次够用）；
  ② 剪枝用 `sed -n '3,$p'`；
  ③ **备份条数要报出来**（每份成功后 `echo "R7SBAK <path>"`），
     装机器打印「39/39」而不是假装「41 份都好了」；
  ④ **三种备份写法都要剪**，否则照样会堆：
     `<file>.bak-pre<stamp>`（装机器自己的）、
     `<file>.bak-<md5[:4]>`（`push_script` 造的「上一份字节」）、
     `<file>.bak.<手写变体>`（早期人写的 `.bak.v617` 之类）。
     ⚠️ **但精确名 `<file>.bak` 不能剪** —— 对 `r7s_net_guard.sh` 来说
     那是回滚看门狗（`r7s_net_rollback.sh`）还原守护时用的那一份。
- **证据**：`tools/r7s_install.py` 的 `prune_old_backups()` 与装机第 0 步；
  2026-12-07 真机实测：修之前每轮新备份都消失、留下 11-13 的老货；
  修之后每个文件正好 2 份（`bak-pre20261207-082405` +
  `bak-pre20261207-082122`），历史 10 份清空；
  扩到三种写法后实测：造 4 个变体 ⇒ 剪完只剩最新的 1 份 +
  **未被碰的** `r7s_net_guard.sh.bak`。
- **首记**：2026-12-07。
- **补充（2026-12-07 晚）**：`/user` 顶层一共 279 项、4.2 GB，其中
  **650 MB 是开发期垃圾**（`overlay.bak.img.old` 512 MB、
  `koreader.kobo.bak` 84 MB、`qpe5.strace` 40 MB，加 148 个历史备份/探针
  残留）。清理方式见 `docs/runbooks/device-tidy.md`。

### T-48 设备**按 80 列折行** ⇒ 一条长命令变成**两条命令**

- **现象**：装机的备份统计说「40/41 份成功」，但真正成功的只有 39 份 ——
  多出来的那一份是**目录** `/user/koreader/`（目录本来就不该备份）。
  差值来自一个被折断的 `echo 'R7SBAK /user/koreader/'` **真的执行了**。
- **根因**：设备的终端按 **80 列**折行。一行超过 80 列时，回显被折成两行，
  而**被折出来的第二行会被 shell 当成一条新命令执行**。
  于是 `[ -f '...' ] && cp ... && echo 'R7SBAK ...'` 这种长行会被拆成
  「前半截失败」+「后半截单独执行」⇒ 后半截的 `echo` 跑出来了，
  但 `cp` 根本没跑 ⇒ 计数说成功、文件其实没备份。
  （与 T-01 同源：命令太长会被设备吃掉；区别是这里**尾巴会执行**。）
- **判据**：统计出来的成功数**比实际多**；或某个「成功」的目标其实是目录；
  或回显里能看到一条命令被折成了两行。
- **处置**：
  ① **每个路径单独一行，用 heredoc 喂给设备**（`while read f; do ... done <<'EOF'`），
     每行都短 ⇒ 不会被折；
  ② 命令行**不要以 `&&` 结尾** —— 以 `&&` 结尾的行是「未完成的命令」，
     shell 会把**下一行接上来**继续 ⇒ 41 条备份命令变成一条 `&&` 链，
     中间任何一个目标在设备上不存在 ⇒ **后面全部不备份**且不报错；
  ③ 备份条数要能**核对**（见 T-47 的 ③）。
- **证据**：`tools/r7s_install.py` 的装机第 0 步与 `prune_old_backups()`；
  2026-12-07 真机实测：改成 heredoc 后统计变成诚实的「39/39」。
- **首记**：2026-12-07。

### T-51 `md5sum` 的**输出形状**是装机的解析契约

- **现象**：文件**明明在设备上**（`ls` 得到），装机却报
  「the device did not finish the downloads … still missing: …」。
  轮询的每一轮都「没看到」这些文件，反复重下直到超时。
- **根因**：装机解析 md5 的正则是 `([0-9a-f]{32})\s+(\S+)` ⇒ 要求设备回的
  是 **「hash␣␣路径」**，而且**那个路径必须是调用方问的那个**。
  busybox 的 `md5sum` 正是这个形状；但**任何替身**（假设备、模拟 busybox 的
  脚本、`md5 -q`）很容易只回 hash，或者回**映射后的路径** ⇒
  解析出来的键对不上请求的键 ⇒ 全部判成「没落位」。
  （`2>/dev/null` 是有意的：busybox 对不存在的文件**只往 stderr 写**，
  stdout 上什么都没有 ⇒ 解析不到就是「没落位」✓ 这条要保持。）
- **判据**：设备上文件存在，但 `device_md5_batch()` 的返回里没有它；
  或者返回的键是**设备路径之外**的东西（例如临时目录前缀）。
- **处置**：
  ① 解析 md5 的代码**只认「hash + 空白 + 路径」**这个形状，不接受裸 hash；
  ② 任何替身 `md5sum` 必须**逐字复刻 busybox 的输出**，
     且回显的路径是**被问的那个路径**，不是它内部的映射路径；
  ③ 文件不存在时**stdout 必须为空**（错误信息走 stderr）。
- **证据**：`tools/r7s_install.py` 的 `_md5_one()` 与 `device_md5_batch()`；
  假设备 `tools/r7s_fake_vendor.py` 的 `md5sum` 包装器（三处都踩过：
  只回 hash / 回映射路径 / 缺文件时回一行零 hash）；
  2026-12-07 离线定位。
- **首记**：2026-12-07。

### T-52 **原厂机路径在公开 CI 里是盲区** ⇒ 洞只能等到用户设备上才暴露

- **现象**：公开文档教新用户跑 `r7s_install.py --stock`，而 `HttpBackend`
  **没有 `push_many`** ⇒ 装机在「推 64 个暂存文件」那一步直接
  `AttributeError` ⇒ **新用户那条命令在原厂设备上必然崩**。
  而公开 CI **全绿**。
- **根因**：公开 CI 没有设备，也没有厂商的 web server ⇒ **`--stock` 路径
  零覆盖**。CI 覆盖的是 telnet 路径（改过的主机），
  而新用户走的是 HTTP 路径 ⇒ 两条路的行为差异没人比过。
- **判据**：**公开文档教的命令**，其代码路径在 CI 里没有任何测试碰到；
  或者某个后端方法「telnet 有、HTTP 没有」而 CI 不会发现。
- **处置**：
  ① **后端接口完整性写进单测**：装机器用到的每个 `backend.<method>()`，
     两个后端都得有（`tools/r7s_install_test.py` 的 `TestBackendInterface`）；
  ② 造一个**假原厂设备**（`tools/r7s_fake_vendor.py`：厂商上传处理器 +
     匿名 FTP 的本地替身）⇒ `--stock` 的传输层可以**离线端到端**跑；
  ③ 把它变成闸门（`stock-test`）⇒ 以后这条路**不许再裸奔**。
- **证据**：`tools/r7s_shell.py` 的 `HttpBackend.push_many`（2026-12-07 补）；
  `tools/r7s_http_backend_test.py` 17 项；闸门 11 → 12 道。
- **首记**：2026-12-07。

### T-53 重启后「设备回来了」**不能只测端口** ⇒ 旧系统还没退干净时是假阳性

- **现象**：发完 `sync; /sbin/reboot`，**5 秒后** `nc -z <IP> 2323` 就「可达」——
  但那时**旧系统还在跑**（设备要几秒才真的退干净）。
  再过一会儿 `/proc/uptime` 才变成 **27 s**（真重启了），而端口早就是开的
  ⇒ 「端口可达」在重启窗口里**必然假阳性**。
- **根因**：`nc -z` 测的是「此刻有没有人在听」，而重启的前几秒旧系统还活着
  ⇒ 端口当然在。真正的判据是「这是不是**一次新启动**」⇒ 只能看
  `/proc/uptime`（内核单调时钟）或**本次**启动的引导日志。
- **判据**：重启后立刻 `nc -z` 通 ⇒ **不能**据此宣布成功；
  要同时看到 `cat /proc/uptime` 是个位到几十秒
  **且** `/user/r7s_boot.log` 末尾出现**本次时间**的 `wrapper start` 行。
- **处置**：
  ① 判定「重启了」＝`/proc/uptime` 归零 ＋ 引导日志出现新的 `wrapper start`；
  ② 判定「网络自己起来了」＝看 `/user/r7s_coldboot.log` 里 `ip=` 从 `none`
     变成实际 IP 的那一行（冷启动探针每 5 s 一行，**这是最硬的证据**）；
  ③ 别在重启窗口里做「端口可达 ⇒ 已恢复」的判断。
- **证据**：2026-12-08 冷启动实测：命令 07:14:47 发出、5 s 后端口仍通，
  07:15:56 的引导日志才是新启动（`wrapper start uptime=6.34`），
  探针 `up=21` 那行 `ip=192.168.1.8` ⇒ 基线（2026-11-06）逐秒复现。
- **首记**：2026-12-08。

### T-54 「两段式 shim 只起 telnetd」= **仍然失联**（telnet 是网络服务）

- **现象**：`r7s-boot-safety` skill 说两段式装时，兜底是「起 telnetd，然后 `exec /user/...`」。
  按字面实现后想当然以为「坏了也能进 telnet 修」—— **并没有**：
  `telnetd` 起来了、`2323` 在监听，但**设备照样连不上**。
- **根因**：**telnet 是网络服务** ⇒ 没有 `wlan0`（= 没有 IP）就**连不上**，哪怕 `2323` 在听。
  而 `wlan0` 是 **guard** 建的（`r7s_net_guard.sh`），guard 由 **wrapper** 起 ⇒
  wrapper 坏了 ⇒ guard 没起 ⇒ 没有 WiFi ⇒ telnet 白起。
  **只起 telnetd 的兜底 = 没有兜底。**
- **判据**：兜底路径里除了 telnetd，**必须同时起 guard**（本机是 `--no-qpe`：wrapper 没跑起来
  ⇒ 原厂脚本也不会跑 ⇒ Qtopia 不会起 ⇒ guard 没有理由等它）。
  自检：`netstat -ltn | grep 2323` 有、`ip -4 addr show wlan0` 无 ⇒ 这就是「看着有通道、其实失联」。
- **处置**：兜底分支写成「起 telnetd ＋ 起 guard（外套退避重启循环，同 wrapper 的监督链）＋
  `while true; do sleep 3600; done` 撑着不退出」；最后那条 `sleep` 不能省 ——
  壳安静退出等于「没装」。
- **证据**：2026-12-08 真机：`/etc/init.d/rcS` 的**最后一行**（`:134`）就是 `/opt/script/startqpe`
  ⇒ 它死了 rcS 直接结束，后面没有任何东西会起来（原厂界面 / WiFi / telnet 全没有），
  而 USB 只编了 mass storage + MTP（**给不了任何命令**）⇒ 坏了只能人到跟前重刷。
  落地的兜底见 `build/r7s/startqpe-shim.sh` 与
  `docs/07-hardware/SPEC-boot-sequence.md` §4.1。
- **首记**：2026-12-08。

### T-60 「停掉监督链」有竞态 ⇒ 可能**在 guard 还没起来之前**就把它停掉

- **现象**：跨重启熔断（`docs/plans/2026-12-09-cross-reboot-link-fuse-spec.md`）的
  「交还设备」分支要停掉 guard 监督链 + guard 本体，再 `exec` 原厂。
  离线沙箱第一次跑出来是：`exec_factory` 出现了，但**整条 trace 里没有 `guard_start`** ——
  监督链刚被 fork 出来，还没跑到 guard 就被 `kill` 掉了。
- **根因**：监督链是**后台启动**的（`setsid … &`），父进程（wrapper）不会等它。
  紧接着就 `kill $!` ⇒ 杀的是「刚 fork、还没干活」的那个进程。
  后果比看上去严重：设备处在**既没有 guard 自愈、又要交给原厂**的空档 ——
  这是所有组合里最糟的一个。
- **判据**：不要用「我启动的那个 pid」当作「guard 已经起来了」的证据。
  **guard 起来之后会写自己的 pid**：`/var/run/r7s_net_guard.pid`（`r7s_net_guard.sh:544`）。
  ⇒ 停之前**先等这个文件出现**（最多等几秒），等不到就说明 guard 从没起来 ⇒ 无需杀。
- **处置**：`fuse_stop_guard()` 先轮询 `/var/run/r7s_net_guard.pid`（≤5 s），
  再 kill 监督链，再按 pid kill guard 本体；日志里写「停掉了」**在**「交还」**之前**，
  这样日志的先后顺序就是事实的先后顺序（沙箱断言 I9 盯的就是这个）。
- **证据**：2026-12-09 离线沙箱 `tools/r7s_boot_sim.py` 场景 T：
  修之前 `D2 guard mode = --no-qpe [mode=(no guard)]` 红、
  `I9 hand-back stops the guard before the factory handoff [stop@8 handoff@7]` 红；
  修之后 20/20 全绿。⚠️ 同样的坑对**任何**「起一个后台守护、随后可能要停它」的代码都成立。
- **首记**：2026-12-09。

### T-61 USB 插上了**还是看不到文件**：MTP 的**内核端**和**用户态 responder**是两回事

- **现象**：设备没起 Qtopia（或者任何没跑 `start_mtp_server.sh` 的状态）时，把 USB 插上，
  电脑端**看不到 `/user` 的文件** ⇒ 容易误判成「USB 这条退路不存在」，
  于是把「保命模式不许 exec 原厂」当成没有代价的设计。
  实测（2026-12-10 真机）：`configs/b.1/f1 -> ../../../../usb_gadget/g1/functions/mtp.gs0`
  **内核端一直绑着**、`configfs` 挂在 `/config`、门卫文件
  `/config/usb_gadget/g1/os_desc/use` **存在** —— 但 `pidof mtp-server` = **none**
  ⇒ 端点在、**用户态 responder 不在** ⇒ 电脑只看到一个空设备。
- **根因**：`mtp.gs0`（内核 FunctionFS 端点）是**开机即绑、不依赖任何进程**；
  而 `mtp-server` 是**用户态 responder**，由 `/opt/script/start_mtp_server.sh` 起
  （`export MTP_ROOT_DIR=/user`）⇒ **谁来起它，决定了电脑端能不能看见文件**。
  谁起？原厂开机链 ⇒ **不 exec 原厂 ⇒ 它就不会起**。
- **判据**：别看内核端有没有绑，**看 responder 在不在**：`pidof mtp-server`
  （空 ⇒ 电脑端必然是空设备）；端点侧看 `/config/usb_gadget/g1/configs/b.1/f1` 指向谁。
- **处置**：任何「不 exec 原厂」的最小化模式，**必须自己起 responder**：
  `/usr/bin/setsid /bin/sh /opt/script/start_mtp_server.sh </dev/null >/dev/null 2>&1 &`
  - ⚠ `mtp-server` 在脚本里是**前台**跑的 ⇒ **必须甩到后台**，否则调用方被卡住；
  - ⚠ **不要调 `start_mtp.sh`**：它 `rm -rf` 再重挂 gadget function + `mount -a` + 写 UDC
    ⇒ 那是一次 USB 重新枚举；内核端本来就好好的 ⇒ 不必要的风险；
  - `/bin/mtp-server` 是软链 ⇒ 默认 PATH 直接能解析 ⇒ **不需要 source `run_env`**。
- **证据**：2026-12-10 真机：`/opt/script/start_mtp_server.sh`（284 B）与
  `/opt/script/start_mtp.sh`（1145 B）已用带 md5 校验的通道拉回原文比对；
  按上面那条命令**活跑一次** ⇒ pid 6623、`cmdline = mtp-server /user`、无报错
  ⇒ 测试后已停掉复原（`pidof mtp-server` = none）。
  原始记录见 `docs/plans/2026-12-09-cross-reboot-link-fuse-spec.md` §4.4。
- **首记**：2026-12-10。

### T-62 「插上 USB 就能救」在这台机器上是**假的**：MTP 要 Qtopia 点头，而 Qtopia 可能根本没起来

- **现象**：设备失联时，第一反应是「插 USB ⇒ 能改 `/user` 里的 wrapper ⇒ 能救」。
  实测（2026-12-10 真机，设备已开机 31.5 h）：**内核端早就绪**
  （`configs/b.1/f1 -> functions/mtp.gs0`、`configfs` 挂在 `/config`、
  门卫文件 `/config/usb_gadget/g1/os_desc/use` 存在），
  但 `pidof mtp-server` = **none** ⇒ 电脑端插上 USB 只看到一个**空设备**。
  ⇒ 「MTP 通道存在」这件事，在 KOReader 路径下**是假的**。
- **根因**：厂商的触发链有**五环**，每一环都要人：
  `插线 → udev(50-udev-default.rules:203 → android_usb_connectable 1)
   → msgnotifier "usbDiskInserted()" 通知 Qtopia → 用户在原厂界面点确认
   → start_upan / start_udisk → start_mtp.sh → start_mtp_server.sh`。
  而 **KOReader 路径（`r7s_last_reader` = koreader）⇒ Qtopia 根本不启动**
  ⇒ 链断在第二环 ⇒ 后面全都不发生。
- **判据**：`pidof mtp-server`（空 ⇒ 电脑端必然是空设备）。
  **不要**用「gadget function 绑好了」当证据 —— 那是内核端，与 responder 是两回事（见 T-61）。
- **处置**：**自己在开机时就起 responder**（wrapper step 1c）：
  `/usr/bin/setsid /bin/sh /opt/script/start_mtp_server.sh </dev/null >/dev/null 2>&1 &`
  - 只起 `start_mtp_server.sh`，**不起** `start_mtp.sh`（后者 `rm -rf` 再重挂 gadget function
    + 写 UDC ⇒ 一次 USB 重新枚举；内核端本来就好好的）；
  - 幂等（`/tmp` 标记，tmpfs ⇒ 重启即失效）；开关 `/user/r7s_mtp_off`。
- **顺带查清的一件事（好消息）**：厂商脚本里的 `ONLY_MTP` 由
  `Qtopia/etc/mtp.conf` **是否存在**决定（`get_system_info:12-22`）。
  本机**有**这个文件 ⇒ `ONLY_MTP=1` ⇒ 厂商的 USB 脚本走**纯 MTP** 分支
  ⇒ **不会** umount `/user`、不会 `fuser -k`、不会跑 mass_storage
  ⇒ 「两端同挂写坏分区」那条风险**对这台机型不成立**。
  ⚠ 但 `start_upan` 的第一件事是 `/opt/script/clear_koreader` ⇒ 它会
  **kill -9 luajit + umount /home/mountpoint + losetup -d**
  ⇒ **在原厂界面点「USB 传输」会杀掉 KOReader** ⇒ 我们的 KOReader 路径下别点它，
  直接用 MTP 客户端连就行。
- **证据**：2026-12-10 真机：`pidof mtp-server` = none；`/opt/image/opt/Qtopia/etc/mtp.conf`
  存在（20 B）；`/opt/script/get_system_info`、`start_mtp.sh`、`start_mtp_server.sh`、
  `start_upan`、`start_udisk`、`clear_koreader` 均已用 md5 校验通道拉回原文比对；
  按上面的命令活跑 responder ⇒ pid 6623、`cmdline = mtp-server /user`、无报错
  ⇒ 测试后已停掉复原。落地见 `build/r7s/startqpe-wrapper.sh`（step 1c）与
  `docs/07-hardware/SPEC-boot-sequence.md` §3 不变量 9。
- **首记**：2026-12-10。

### T-63 文档里写死的**设备侧 md5 会漂移** ⇒ 照旧数字判「设备跑的是哪一版」会判反

- **现象**：2026-12-10 装机后复核引导链，发现 `AGENTS.md` §1 与 §3.4 硬规则 1 里写的
  「设备 md5 = `781682c4`（shim）/ `65cc24ff`（wrapper）」**与设备真值都不一致**：
  实际 `/opt/script/startqpe` = `24427acc`（= 仓库 `build/r7s/startqpe-shim.sh`）、
  `/user/r7s_startqpe.sh` = `dd023401`（= 仓库 wrapper），而 `/opt/script/startqpe.bak`
  是**上一版 shim**（`781682c4`）—— 文档写成「上一版 wrapper」。
  ⇒ 照文档去核「设备跑的是哪一版」会得出**相反的结论**（以为 shim 从没更新过）。
- **根因**：md5 是**装机那一刻**手工抄进文档的快照；此后每次改脚本并装机，数字就漂。
  没有任何机制让它跟着装机走 ⇒ **静默过期**。
- **判据**：**不要相信文档里的 md5**，每次装机后现查：
  `md5sum /opt/script/startqpe /user/r7s_startqpe.sh`
  再对 `md5 -q build/r7s/startqpe-shim.sh build/r7s/startqpe-wrapper.sh`。
  文档里那行只能当「上次装机时的样子」。
- **处置**：装机收尾**同一轮**把 `AGENTS.md` §1/§3.4 的 md5 一起订正并提交
  （本轮已做：`24427acc` / `dd023401` / `.bak` = 上一版 shim）。
  更稳的做法：让装机脚本自己写 `manifest.tsv` 的 md5 列，机器记，别靠人抄。
- **证据**：2026-12-10 真机 `md5sum /opt/script/startqpe` = `24427acc…`、
  `/opt/script/startqpe.bak` = `781682c4…`；仓库 `md5 -q build/r7s/startqpe-shim.sh` =
  `24427acc…`（与设备逐字节一致，diff 空）；`AGENTS.md` 原文写 `781682c4…` / `65cc24ff…`。
- **首记**：2026-12-10。

### T-64 「文档说会弹选择器」，但**装机脚本根本不写那个 marker** ⇒ 新装用户第一次开机直接进原厂

- **现象**：2026-12-11 复核「新用户最终是不是 `--no-qpe`」时查出来的：
  `/user/r7s_chooser_on` 是 wrapper 闸 2 的**唯一**开关
  （`build/r7s/startqpe-wrapper.sh` 的 `elif [ -f /user/r7s_chooser_on ]`），
  **没有它就直接 `exec` 原厂** —— 既不弹选择器、也不起 KOReader。
  而整个装机链（`tools/r7s_install.py`、`build/r7s/manifest.tsv`、`docs/runbooks/**`、
  公开 `INSTALL.md`）**没有任何一处创建它** ⇒ 公开用户按文档装完、第一次重启 ⇒
  **进的是原厂**，而同一份文档 §6.2 的验收判据 3（`own=koreader`）**必然不通过**。
- **根因**：manifest 里的 marker 行被 `row_class()` 判成「**不是文件**」（只登记、不安装）
  ⇒ 容易以为「登记过 = 会创建」；而选择器 marker **连登记都没有** ⇒ 双重落空。
- **判据**：离线模拟器场景 A（`marker=False`）的 trace = `5. exec_factory` 且 `ko_count=0`
  ⇒ 这正是「装机后的真实状态」；对照场景 G（marker 在 + `last_reader=koreader`）
  = `guard_start argv=[--no-qpe]` + `chooser_run argv=[]`。
  真机判据：`ls /user/r7s_chooser_on` 不存在 ⇒ 开机必进原厂（而不是「没选」）。
- **处置**：装机（`takeover()`）现在写三个 marker：`r7s_chooser_on`（弹框）、
  `r7s_link_fuse_on`（熔断开关）、`r7s_link_armed`（武装）。
  每个都**一条短命令 + 查 rc**（设备的行缓冲会截断长命令 ⇒ 一个 `touch` 一行）。
  存量设备手工补：`touch /user/r7s_chooser_on`。
- **证据**：2026-12-11 全仓搜索：`r7s_chooser_on` 只出现在
  `build/r7s/startqpe-wrapper.sh`、`build/r7s/r7s_net_rollback.sh`、
  `tools/r7s_guard_check.sh`、`tools/r7s_boot_sim.py` 和一份**归档**脚本里 ——
  **装机路径上一处都没有**；`tools/r7s_install.py` 的 `row_class()` 把
  `kind == marker` 的行判成「不推送」（`install()` 里 `continue  # markers ... not ours to push`）。
- **首记**：2026-12-11。

### T-55 装机器的备份步骤**必须在 remount 之后** ⇒ 否则 `.bak` 静默为空

- **现象**：装机跑完了，`/opt/script/startqpe.bak` **却不存在**（首次装机尤其明显），
  而公开文档承诺「`.bak` = 原厂脚本」。回退位是空的 ⇒ 文档承诺与实际不符。
- **根因**：`/opt` 是 **ro** 的 overlay，`cp` 跑在 `mount -o remount,rw /opt` **之前**
  ⇒ 内核回 `Read-only file system`；而那条命令带着 `2>/dev/null` **且没有查 rc**
  ⇒ 失败**完全不可见**，装机器继续往下走，等发现时引导文件已经被换掉了。
- **判据**：装机后 `ls -l /opt/script/startqpe.bak` 缺失（首次装机）/ md5 不是期望值；
  或日志里 `cp` 之后没有任何回显也没有 `rc=`。
- **处置**：备份步骤挪到 remount 之后**并检查 rc**；失败要么当致命错误，
  要么明确打印 WARNING —— 不能让「回退位是空的」这件事静默通过。
- **证据**：2026-12-08 外部 review 读代码发现（`tools/r7s_install.py` 的 `takeover()`
  步骤顺序：备份在 remount 之前）。本项目设备上的 `.bak` 是**手工**在 remount 之后做的
  ⇒ 设备是好的，**装机器这条路是坏的**（已在同轮修掉：顺序 + rc 检查 + 失败还原 +
  `remount,ro` 也查 rc）。
- **首记**：2026-12-08。

### T-56 设备里的 telnetd 绑在 **IPv6 通配地址**上 ⇒ `/proc/net/tcp` 里查不到端口

- **现象**：影子测试里想在**设备内部**确认「telnetd 真的在听」，于是
  `grep ':0913 ' /proc/net/tcp`（0913 = 2323 的十六进制）⇒ **一条都没有**，
  看起来像「端口根本没监听」—— 可同一时刻 Mac 侧 `nc -z <device> 2323` **秒连成功**。
- **根因**：这台机器的 telnetd 监听的是 **`::`（IPv6 通配，双栈）**，不是 `0.0.0.0` ⇒
  套接字落在 **`/proc/net/tcp6`** 里，`/proc/net/tcp` 只有表头（实测 `wc -l` = 1）。
- **判据**：`cat /proc/net/tcp | wc -l` = **1**（只有表头）而
  `cat /proc/net/tcp6 | wc -l` = 3；`netstat -lnt` 显示 `tcp 0 0 :::2323 :::* LISTEN`。
  ⇒ 「设备内部 grep 不到端口」**不等于**「端口没监听」。
- **处置**：设备**内部**查端口用 `netstat -lnt`（或 grep `/proc/net/tcp6`）；
  设备**外部**用 `nc -z`（那才是判据，AGENTS.md §0.2 第 5 条已写「`ping` 不能当设备在不在」，
  这里补一条同族的坑：**设备内部的 `/proc/net/tcp` 也不能**）。
- **证据**：2026-12-08 22:33–22:38 真机实测（影子测试第 3 轮）；
  原始记录 `artifacts/logs/r7s-shim-shadow-test-20261208.log` §5.1。
- **首记**：2026-12-08。

### T-57 `ps | grep -c` 数的是**行**，不是进程 ⇒ 同一时刻能读出 4 和 2 两个数

- **现象**：判「真守护还在不在」，`ps | grep -c '[r]7s_net_guard.sh'` 同一台设备、
  同一分钟里读出 **4** 和 **2** 两个值 ⇒ 差点当成「守护掉了两个」。
- **根因**：① `ps` 在这台机器上输出**超长 cmdline 会折行**（`ps | wc -l` = 139，
  远大于进程数）；② 进程 **fork 出但在 exec 之前**的子进程**沿用父进程的 cmdline**，
  ps 会把它**另列一行** ⇒ 守护正好在 fork 辅助命令（ifconfig / wpa_cli 等）时，
  同一行 cmdline 会出现 2 次 ⇒ 计数在 2 与 4 之间跳。
- **判据**：`ps | grep -c <pattern>` 的数字**会跳** ⇒ 不能当判据；
  要看**完整 `ps` 输出 + pid**（真守护 = 监督链 + 本体两个 pid，本例 1418 / 1422）。
  ⚠️ 同族提醒：别拿这个数字去判断「有没有双守护」——双守护要看 **pid 个数**。
- **处置**：判进程存活用 pid / 完整 ps 行；判端口在听用外部 `nc -z`（见 T-56）。
- **证据**：2026-12-08 22:29 / 22:33 / 22:36 三次读数（4 → 2 → 4 → 2），
  同一时刻 `ps | grep '[r]7s_net_guard.sh'` 只有 1418 + 1422 两行；
  原始记录 `artifacts/logs/r7s-shim-shadow-test-20261208.log` §5.2。
- **首记**：2026-12-08。

### T-58 「这一步失败是良性的吗」**不能匹配错误文本** —— 设备自己就会打出那句话

- **现象**：装机器的备份步骤在设备上真的失败了（`/opt` 写满 / I/O 错），装机器却打印
  「the previous boot file disappeared while backing it up」当良性放行 ⇒ **写出新引导文件、
  回退位空着** —— 正是它上一轮修复要杜绝的那种不可恢复状态。
- **根因**：判定写的是 `if "no such file" in out`。而这句话在这个场景里**必然出现**：
  `cp` 失败 ⇒ `.bak` 没生成 ⇒ **同一段脚本的下一行**
  `b=$(md5sum /opt/script/startqpe.bak | cut -d' ' -f1)` 由 busybox 的 `md5sum`
  自己打印 `md5sum: /opt/script/startqpe.bak: No such file or directory`
  ⇒ 任何失败（ENOSPC / EIO / ro 文件系统）都被读成「源文件消失了」。
  ⚠️ 两条单测本来是绿的，因为**桩输出里没有 md5sum 那一行** —— **桩比真机客气**。
- **判据**：判定只认**设备状态**：`backup_ok=0` 时看 `src_after=present/absent`。
  源文件还在而备份没成 ⇒ **致命**，与错误文本长什么样无关。
- **处置**：脚本里补一行 `if [ -f /opt/script/startqpe ]; then echo src_after=present; …`;
  错误文本只用来打印，不参与判断。补一条**带 `md5sum` 报错行**的单测
  （`test_error_text_the_device_prints_itself_is_not_a_verdict`）。
  同族：`/opt` 的 `remount,ro` 必须放在 `finally` 里 —— 否则任何 `raise`
  都把 overlay 留成 rw（正常收尾才 remount 是不够的）。
- **证据**：2026-12-09 用测试桩复现（`cp: write error: No space left on device` ＋
  `md5sum: … No such file or directory`）：修复前打印「disappeared」并继续写引导位；
  修复后 `could not back up the previous boot file -- refusing to install`，
  且最后一条命令是 `remount,ro`（`/opt` 回只读）。单测 49 项全过。
- **首记**：2026-12-09。

---

### T-59 恢复 `/opt/script/startqpe` 要删**可写层**那一份 —— 删 `/opt/...` 会留下 whiteout

- **现象**：设备装完引导壳后，想把引导位换回原厂。按直觉执行
  `rm /opt/script/startqpe` 再重启 ⇒ **设备仍然起不来**，而且 `ls -l /opt/script/`
  里连 `startqpe` 都不见了（看起来像「文件被删干净了」）。
- **根因**：`/opt` 是**只读 overlay**：
  `overlay /opt overlay ro,lowerdir=/opt_orig,upperdir=/overlay/system,workdir=/overlay/system_work`。
  原厂 `/opt/script/startqpe` 是只读层里的一个**软链**（→ `startqpe_guowen_v6`，
  md5 `77a8bc13dfec138cea1088c71df6cd31`，6193 B）；我们的安装只在可写层
  `/overlay/system/script/startqpe` 盖了一个同名**普通文件**（md5 `24427acc…`，5524 B）。
  **通过 `/opt` 删** = 在可写层**创建一个 whiteout**（`c 0,0`），它的语义正是
  「这里什么都没有」⇒ 只读层那份**继续被遮住**，合并视图里查不到它。
- **判据**：想看真实原始状态，**绕开合并视图**，直接读两层：
  `ls -l /overlay/system/script/startqpe`（可写层，我们的文件在不在）与
  `md5sum /opt_orig/script/startqpe`（只读层，原厂文件在不在、是什么）。
  两者都在 ⇒ 当前生效的是可写层那份。
- **处置**：恢复原厂 = 删**可写层那一份**（`/overlay` 本来就是 `rw`，**不需要**
  `remount,rw /opt`）：
  ```sh
  rm /overlay/system/script/startqpe
  sync; reboot
  ```
  重启后 `ls -l /opt/script/startqpe` 应重新变回软链、md5 = `77a8bc13…`。
  ⇒ 同理，**引导位本身不需要备份镜像**：它躺在只读层，装机器写不到它。
  这也是 `tools/r7s_backup.py` 只做「快照 + 恢复配方」而不抄 488 MB 分区的原因。
- **证据**：2026-12-09 真机只读核对 —— `/proc/mounts` 的 overlay 参数、
  `/opt_orig/script/startqpe -> startqpe_guowen_v6`（`md5sum` 得 `77a8bc13…`，
  `wc -c` = 6193）、`/overlay/system/script/startqpe` = 5524 B / `24427acc…` /
  mtime `Dec 8 21:35`、合并视图 `/opt/script/startqpe` 同为 `24427acc…`。
  ⚠️ 「删可写层后只读层会重新露出来」是 overlayfs 的语义，**本轮没有在真机上
  删除验证**（那是动引导位）；上机恢复时按处置里的 md5 判据验收。
- **首记**：2026-12-09。

### T-66 设备 telnet 的 hex 通道：**长度不对齐会越界、socket 会随机截断**

- **现象**：从设备往 Mac 取一个 2 629 366 B 的文件，分 64 KB 一块拉：
  拉到第 928 块（offset 1 900 544）时 `RuntimeError: device said 65536 B,
  decoded 29584 B` —— 传输被**砍掉一半**；而更早一次跑，尾块直接抛
  `ValueError: off and length must be multiples of 2048`。
- **根因**：两个独立的原因。
  ① **对齐**：`pull_chunk()` 走 busybox `dd bs=2048 skip=N count=M`
  ⇒ offset 与长度**都必须是 2048 的倍数**；而文件长度 2 629 366 **不是**
  ⇒ 最后一块必然越界。
  ② **截断**：telnet 那一趟最多带 ~200 KB 的十六进制文本（`od -An -v -tx1`
  每字节 3 个字符）⇒ socket 缓冲区到顶就断，**随机**发生（不是固定偏移，
  第一次跑 40 块全过，第二次跑在第 28 块断）。
- **判据**：报 `device said N B, decoded M B`（M < N）⇒ **块太大或 socket 断了**，
  不是文件坏了 —— 重试同一块即可（已收到的字节不作数）。
  报 `off and length must be multiples of 2048` ⇒ **尾块没对齐**。
  ⇒ **永远别用「并发开第二条 telnet」提速**：设备 telnetd **只接一个连接**，
  2026-12-10 实测并发那次解码只剩 6672 B（比单连接更糟）。
- **处置**：分块（64 KB 最稳）＋ **每块重试 5 次** ＋ **断点续传**
  （把进度写进 sidecar，崩了从断点接着拉，不要攒在内存里最后一次性落盘）。
  尾块用 `bs=1 skip=off count=n`（`pull_bytes()`）单独取。
- **证据**：2026-12-10/11 实测：64 KB 块正常；128 KB 块掉到 6672 B；
  1 MB 块掉到 191 874 B；256 KB 块掉到 196 480 B ⇒ 上限在 ~192 KB。
  修好后 2 629 366 B 全部取回，**md5 与设备侧记录一致**
  （`192ae5b689e0a5fb33936453a52cc31d`）。
- **首记**：2026-12-11。

### T-67 `busybox ls` 把中文文件名显示成 `??????` ⇒ 真名只能靠 `find`，且不能靠中文路径

- **现象**：设备自带的中文字体目录是 `/user/.字体/`，文件名也是中文
  （`仓耳今楷01-27533-W01.ttf`、`一加莹黑by宁静之雨，微信公众号njzyshare.ttf`）。
  `ls -l /user/.字体/` 打出的是 `/user/.??????/????????????01-27533-W01.ttf`
  ⇒ **大小能看见、名字看不见**。
- **根因**：busybox 的 `ls` 在这个 locale 下把非 ASCII 字节按字节打印
  （每字节一个 `?`）⇒ **名字信息全丢**；而 `find` 走的是内核 `readdir`
  ⇒ 打印的是**原始字节** ⇒ 中文名完整。
- **判据**：想确认中文名 ⇒ 用 `find ... -print`（`ls` 不可信）；
  想确认大小 ⇒ `ls -l` 仍可用（文件名部分当 `?` 看）。
  ⚠ **不要把中文路径打进 telnet 命令**（Mac 侧 shell 与设备两侧的编码都要对上，
  失败时是静默的「文件不存在」）。
- **处置**：**用通配符绕开中文**：`/user/.*/` 匹配所有隐藏目录，
  `find /user -maxdepth 2 -type d -name '.*'` 列出隐藏目录，
  再 `find "$d" -maxdepth 1 -type f -name '*.ttf'` 列字体 ——
  全程**不出现一个中文字符**（见 `build/r7s/koreader-port/apply.sh` §1j 的字体安装段）。
  ⚠ 用 `for f in $(find ...)` 会有**分词**问题（文件名含空格就断）⇒
  用 `while IFS= read -r f` 从临时文件读（顺带避免管道子 shell 吃掉计数器）。
- **证据**：2026-12-11 真机 `ls -l /user/.*/*.ttf` 打出 `??????`，
  同一条命令换成 `find /user -maxdepth 3 -name '*njzyshare*' -print` ⇒
  `/user/.字体/一加莹黑by宁静之雨，微信公众号njzyshare.ttf`（中文完整）。
- **首记**：2026-12-11。

### T-68 引导链模拟器里的两处**墙钟判据** ⇒ 机器一忙就偶发「22/23」

- **现象**：2026-12-11 跑整套闸门（`python3 tools/r7s_update.py gates`）时
  `boot-sim` 报 **22/23**；**单独重跑却是 23/23**，再跑又 23/23。
  ⇒ 一次**假红**，差点被当成「wrapper 改坏了」。
- **根因**：`tools/r7s_boot_sim.py` 的沙箱里有两处判据依赖**墙钟**，而机器一忙就翻车：
  ① `proc.communicate(timeout=4)`：**超时 ⇒ 进程还活着 ⇒ 记成 blocked**
     （KOReader 那条正常路径）。⇒ 脚本只是**晚了几秒**才正常退出，也会被误判成
     「还在驻留」⇒ 该场景的断言失败。
  ② 固定 `time.sleep(1.5)` 给**脱离的子 shell**（降级兜底那条路）留写 trace 的时间
     ⇒ 机器忙时它还没写完就读 ⇒ 少一条 EFFECT ⇒ 同样判失败。
- **判据**：**「22/23」但单独重跑是 23/23 ⇒ 先怀疑 harness，别急着怀疑被测代码**。
  真回归的特征是**稳定复现**（连跑 N 次都挂同一个场景）。
  ⇒ **判据**：连跑 3 次；3 次都挂同一个场景 ⇒ 真回归；挂的场景飘 ⇒ harness 抖。
- **处置**：① 超时从 4 s 提到 **15 s**（判据是「到点它**还**活着吗」，不是
  「它**没**在 4 s 内退出」）；② 固定 sleep 之后加一段**等 trace 稳定**的轮询
  （连续两次读数相同即认为不再增长，上限 8 s）。
  ⚠ 代价：停在 KOReader 那条路（沙箱里是 `sleep 30`）的场景要多等 11 s。
- **证据**：2026-12-11 —— 闸门里 22/23，随后 6 次单独跑全部 23/23；
  改动后 4 次连跑全部 23/23。
- **首记**：2026-12-11。

### T-69 主机看不到 MTP 设备 ⇒ **先查 VBUS，再谈 responder**

- **现象**：2026-12-12 真机跑熔断 trip（保命模式）时，插 USB 后
  ① 充电指示不亮、② Mac 上（Commander One）**看不到任何 MTP 设备**、
  ③ 设备侧 `mtp-server /user` **在跑**（pid 1432）、`/config/usb_gadget/g1`
  的函数齐全、`/config/usb_gadget/g1/UDC` 已绑 `5100000.udc-controller`、
  `/dev/mtp_usb` 在。
- **根因**：**物理层根本没通**，在 MTP 之下：
  `/sys/class/power_supply/usb/online = 0`、`ac/online = 0`、
  `battery/status = Discharging` ⇒ **VBUS 没到设备**；
  `/sys/class/udc/5100000.udc-controller/state` = **`not attached`**；
  Mac 侧 `system_profiler SPUSBDataType` 只列得出 Apple 自己的 root hub。
  ⇒ 设备侧软件是对的（responder 在跑、gadget 配好、UDC 已绑），
  **主机看不到是因为线/口这一段没供上电**（换线/换口/别走无供电 hub）。
- **判据**（按这个顺序查，别一上来就怀疑 responder）：
  1. `cat /sys/class/power_supply/usb/online` —— **0 ⇒ 没 VBUS ⇒ 是物理问题，MTP 无从谈起**；
     （SPEC §5 第 1 条：**判外部供电用 `usb/online` + `battery/status`**，`ac/online` 不可靠）
  2. `cat /sys/class/udc/*/state` —— **`not attached`** ⇒ 主机没接上；
  3. 主机侧 `system_profiler SPUSBDataType` —— 连都没有 ⇒ 枚举没发生；
  4. 以上都正常 ⇒ 才轮到查 `ps | grep -F mtp-server` 与 gadget 函数。
  ⚠ 另注：**本机「开着插电 ≈ 白插、关机才充得进去」**（SPEC §5 第 18 条），
  所以**「没在充电」不能单独当 USB 没插好的证据**，要跟 `usb/online` 一起看。
- **处置**：换一根**确实能充电**的线（数据+电源都通的），直插 Mac 别走无供电 hub；
  插上后让设备侧 `usb/online` 变 1，再看主机枚举。
  ⚠ **别调 `/opt/script/start_mtp.sh`**：它会 `rm -rf` 再重挂 gadget function +
  `mount -a` + 写 UDC ⇒ 那是一次 USB 重新枚举（内核端本来就好好的 ⇒ 不必要的风险）。
- **证据**：2026-12-12 真机保命模式那轮的全部读数（见上）＋ 熔断 trip 本身
  **已验证成功**（`/user/r7s_boot.log`：`fuse: streak=2 recorded` →
  `life mode: link fuse tripped (streak=2), telnetd+guard only` →
  `life mode: link recovered -> the normal path returns on the NEXT boot`），
  telnet 2323 全程可达 ⇒ **熔断的保命模式不依赖 MTP 也能活**。
- **首记**：2026-12-12。

---

## 6. 怎么往这份文档里加东西

1. **当场写**。根因查清了就把条目补上，别等会话结束 —— 会话结束就容易忘。
2. **写判据，不写心情**。「现象与预期不符」不算判据；「回包 name 与发出的对不上」才算。
3. **给证据**。命令、日志片段、提交号、实测日期，至少一条。
4. **已经别处成文的就指路**，别复制正文（避免两份文档打架）。
5. **新坑先看速查表有没有** —— 有就是老坑复发，补一条「复发记录」比新开一条有用。

相关：
- 项目铁律与路由表：`AGENTS.md`
- 设备事实完整版：`docs/07-hardware/SPEC-device-facts.md`
- 开机引导链：`docs/07-hardware/SPEC-boot-sequence.md`
- 调试手册：`docs/debug/2026-10-17-koreader-porting-debug-handbook.md`
- 设备通道操作手册（含传输陷阱细则）：`.agents/skills/r7s-device-debug/SKILL.md`
- 开机路径陷阱细则：`.agents/skills/r7s-boot-safety/references/traps.md`
