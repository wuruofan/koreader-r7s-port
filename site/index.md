---
title: 装机向导
layout: default
# 全局 `_config.yml` 的 permalink 只管 posts，对页面无效：页面 URL 由源路径决定
# （site/index.md 会变成 /site/）。写在这里才落在站点根。
permalink: /
---

<style>
/* 风险提示框。minima 主题没有 .notice 这套类，不写样式的话，最重要的那几段
   提示会和正文长得一模一样。
   ⚠️ 这里不要用 prefers-color-scheme 只换背景色：这个版本的 minima 没有深色
   皮肤，页面底色始终是白的，光把框换成深色只会得到「深底深字」，手机上读不清。
   所以颜色固定为浅底深字。 */
.notice {
  margin: 1.1em 0;
  padding: 0.85em 1.05em;
  border-left: 4px solid #3b7dd8;
  border-radius: 3px;
  background: #f1f6fc;
  color: #1f2733;
}
.notice.warn {
  border-left-color: #d9534f;
  background: #fdf2f1;
}
.notice p:first-child { margin-top: 0; }
.notice p:last-child { margin-bottom: 0; }
</style>

# 国文 R7s 装机向导

这一页写给第一次装的人：一步一步来，每一步都说明做完之后该看到什么。
只想看命令的话，[README](https://github.com/wuruofan/koreader-r7s-port#快速开始) 里有一份浓缩版。

<div class="notice">
<strong>全程大约 30 到 45 分钟，其中两次需要人在设备旁边。</strong>
装好之后，这台设备会开机自动联网、开机直接进 KOReader。
</div>

<div class="notice warn">
<strong>先说一下风险。</strong>这条路会替换设备的开机引导文件。换坏了，设备开机会既没有网络
也没有界面，而 USB 口只能当 U 盘用，给不了命令行，只能有人到设备跟前处理。
第 2 步的快照就是为这种情况准备的，请不要跳过。

另外，「从原厂状态一条命令装完」这条路径还没有在真正的原厂设备上整机验证过，
第 3 步之前值得再读一遍上面这段。
</div>

## 准备

| 需要 | 说明 |
|---|---|
| 一台国文 R7s | 型号 `epd78a`，屏幕背面或包装上能看到 |
| 一台电脑 | macOS 或 Linux，要能跑 Python 3.8 以上。Windows 见下面的说明 |
| 同一个 WiFi | 电脑和设备连同一个路由器或热点 |
| 30 到 45 分钟 | 大部分时间在等下载 |

Windows 没有验证过。装机时要调 <code>sh</code> 脚本，还要用主动模式的 FTP（数据连接由设备
连回电脑），环境配不对的表现是「能拿到 root、文件拉不回来」，而不是报错。逐项要求、怎么判断
自己处在哪种网络模式，见
<a href="https://github.com/wuruofan/koreader-r7s-port/blob/main/docs/runbooks/host-environment.md">docs/runbooks/host-environment.md</a>。

---

## 第 1 步 · 在设备上：连 WiFi，开「WiFi 传输」

这一步得人来，脚本代替不了。

1. 长按电源键开机，等原厂界面（Qtopia）起来。
2. 在原厂界面里连上你的 WiFi。
3. 打开「WiFi 传输」，有的固件叫「WiFi 传书」或「网络传输」。
4. 屏幕上会显示这台设备的 IP，形如 `192.168.1.23`，记下来。

原厂开机不联网不是坏了，是设计如此。厂商的引导脚本只有在 `mac.txt` 不存在时才会碰 WiFi，
而这台机器上那个文件是存在的，所以那个分支永远不跑。装完之后就不用管了，网络守护每次
开机都会自己把链路拉起来。

做完之后：屏幕上有一行 IP 地址。

---

## 第 2 步 · 在电脑上：先拍一张快照

```bash
# 克隆下来主要就为这一步（只读，不改设备上的任何东西）
git clone https://github.com/wuruofan/koreader-r7s-port.git
cd koreader-r7s-port
python3 tools/r7s_backup.py --host <刚才记下的IP> --backend http
```

它做三件事：读一遍设备状态，把原厂那个 6 KB 的引导文件拷下来，再写一份 `manifest.txt`，
里面是实测 md5 和万一设备起不来时怎么放回去的命令。

之所以排在装机前面：下一步会替换 `/opt/script/startqpe`，那是开机脚本的最后一行，也是唯一
会启动 telnetd 的文件。它坏了，设备开机既没网络也没界面，只能有人到设备跟前。
所以这份快照请留在电脑上——设备起不来的时候，恰好就是你读不到设备里东西的时候。

做完之后：屏幕上打印一段 `state: factory`（如果打印 `modified`，说明这台机器以前被改过），
当前目录多出一个 `r7s-backup-<日期>/`。

---

## 第 3 步 · 在电脑上：跑一条命令

<div class="notice warn">
<strong>这条命令是整条链路里最没把握的一步。</strong>下面这条 <code>--stock</code>
（从原厂状态一条命令装完）<b>从未在真正的原厂设备上整机跑通过</b>，整条链路只在离线的
「假原厂设备」（厂商 web server 和 FTP 的本地替身）上验过传输层。设备参数、显示方向、
拿 root 的方式都是真机实测的，但第一次在原厂机上跑它，风险比在已经装过的设备上跑要高。
第 2 步的快照别跳，那就是你的退路。
</div>

<div class="notice warn">
<strong>这一步会顺带装上微信读书插件。</strong>它是第三方插件，2026 年 12 月 3 日起
微信读书封过一批用第三方插件的账号，12 月 4 日官方发了声明，点名了 KOReader 的这类插件。
用不用、用哪个账号，风险自负；不想要就加 <code>--no-plugin</code>，KOReader 本体照常装。
</div>

<div class="notice warn">
<strong>它靠厂商固件里的一个漏洞拿 root。</strong>原厂设备没有命令通道，脚本是借「WiFi 传输」
的上传处理拿到 root 的（原理和约束在 INSTALL 的第 3 节）。这个漏洞对所有同型号设备都成立，
所以这条命令只该对着你自己的设备跑，不要拿它去碰别人的机器。
</div>

```bash
# ① 建议先写好维护通道的口令（文件内容就是口令本身）
printf '%s' '你的口令' > /tmp/r7s.pass && chmod 600 /tmp/r7s.pass

# ② 装机（一条命令做完所有事）
python3 tools/r7s_install.py --stock --host <刚才记下的IP> --takeover \
    --backdoor-pass-file /tmp/r7s.pass
```

<div class="notice warn">
<strong>2323 默认没有口令。</strong>加上 <code>--backdoor-pass-file</code> 之后，口令在装机时
就写进设备，从第一次开机起就要口令，中间不会出现「无口令 root shell」的窗口。口令只在开机
时读一次，所以装完再补设，得重启才生效。
</div>

这条命令会自己做完所有事：

| 阶段 | 做什么 | 大约多久 |
|---|---|---|
| 0 | 下载官方 KOReader 包（核对 sha256），打成 tar 包推给设备 | 3–8 分钟（41 MB） |
| 1 | 下载微信读书插件（版本与摘要钉在登记表里） | 30 秒 |
| 2 | 应用设备适配（显示、触摸、前光、电源、旋转） | 10 秒 |
| 3 | 装网络守护和开机引导 wrapper | 10 秒 |
| 4 | 逐项核对 md5，跑自检 | 30 秒 |

做完之后：屏幕上打印一段验收结果，全是 `ok`。

命令找不到设备也没关系：它会在网段里找 2323 端口，用设备自报的型号 `epd78a` 确认身份，
不依赖任何私有标识。当然也可以直接用屏幕上那个 IP，加 `--host <IP>`。

---

## 第 4 步 · 在设备上：重启

这一步同样得人来。

| 方式 | 怎么做 | 需要网络吗 |
|---|---|---|
| 软重启 | 设备 shell 里 `sync; /sbin/reboot` | 需要通道还活着 |
| 硬断电 | 长按电源键 6 秒以上，再短按约 1 秒上电 | 不需要 |

硬断电的判据是 `pmu_powkey_off_time = 6000 ms`，从按下算起，松手即取消。屏幕出现
「正在充电」界面，说明断电成功。长按之后等满 20 秒左右再松手。

做完之后：大约 20 到 30 秒，屏幕上出现 KOReader。

---

## 第 5 步 · 验收

前三条机器就能判断，第四条得人眼看。

```bash
# 1. telnet 2323 在 20 到 30 秒内可达
nc -z <设备IP> 2323 && echo OK

# 2. 网络守护健康
python3 tools/r7s_shell.py --exec 'cat /user/r7s_net.status'
#    期望：healthy carrier=1 ip=... supp=1 kills=0

# 3. KOReader 起来了，原厂界面没抢屏
python3 tools/r7s_shell.py --exec 'tail -3 /user/r7s_coldboot.log'
#    期望：qp=0 ko=1 own=koreader

# 4. 方向对、墨水屏波形可接受 —— 这一条只能人眼看
```

第四条会看一张标定图（黑块和箭头）：黑块在左上角，箭头朝上，四周边框完整。不对的话看
[INSTALL.md §7](https://github.com/wuruofan/koreader-r7s-port/blob/main/INSTALL.md)。

---

## 第 6 步 · 安全收尾

| 事项 | 怎么做 |
|---|---|
| 关掉「WiFi 传输」 | 在原厂界面里关掉。原厂的 FTP 和 HTTP 没有认证，同网段任何设备都能读写你的阅读器；只有进原厂界面时才有这个面，进 KOReader 就不启动 |
| 给 2323 设口令 | 第 3 步带了 `--backdoor-pass-file` 就跳过这一行；否则在设备上建 `/user/r7s_backdoor.pass`，下次重启生效 |
| 或者干脆关掉 2323 | `touch /user/r7s_boot_telnet_off`，下次重启后这个端口就不存在了 |

2323 默认没有口令，等于一个 root shell。它只在你的 WiFi 网段内可达，但同网段任何人都能
直接拿到 root。咖啡厅、公司、酒店、共享热点这类环境，不要开着这个通道用这台设备。

忘了口令也不是死局：KOReader 菜单里的「终端」插件打开就是 root shell，不要口令也不要网络。
详见 [INSTALL.md §8.1](https://github.com/wuruofan/koreader-r7s-port/blob/main/INSTALL.md)。

---

## 卡住了

| 症状 | 多半是 |
|---|---|
| 设备连不上 | 没连 WiFi，没开「WiFi 传输」，设备睡了（原厂就是会睡，按电源键唤醒），或者不在同一网段 |
| HTTP 注入没反应 | 「WiFi 传输」没开；或者注入串里带了空格、`&`、`"` |
| telnet 2323 连不上 | 守护还没起来，或者正在自愈。看 `/user/r7s_net.status`，别手动 down 网卡 |
| 屏幕全黑、全白，方向反了 | 显示路径没合上，跑 `python3 tools/r7s_verify.py geom` |
| 墨水残影严重 | 波形被改成了 GC16 或 GL16，改回 `EINK_CLEAR_MODE`（`/user/r7s_wave_policy`） |
| 点击没反应但屏变了 | 输入独占（grab）开着，用 `KO_DONT_GRAB_INPUT=true` 关掉 |
| 装完还是原厂界面 | `/user/r7s_last_reader` 里没有 `koreader`，在开机选择器里选一次 KOReader |

更细的排错见 [INSTALL.md §9](https://github.com/wuruofan/koreader-r7s-port/blob/main/INSTALL.md)。

---

## 想了解更多

| 想知道的 | 去哪看 |
|---|---|
| 设备到底有什么（SoC、屏幕、内核、电池） | [设备事实](https://github.com/wuruofan/koreader-r7s-port/blob/main/docs/07-hardware/SPEC-device-facts.md) |
| 会撞到哪些坑（每个都有判据） | [踩坑总账](https://github.com/wuruofan/koreader-r7s-port/blob/main/docs/traps-and-pitfalls.md) |
| 怎么改端口层和开机脚本 | [移植文档](https://github.com/wuruofan/koreader-r7s-port/tree/main/docs/06-koreader-port) |
| 维护者平时怎么干活 | [runbooks](https://github.com/wuruofan/koreader-r7s-port/tree/main/docs/runbooks) |
| 微信读书插件 | [weread.koplugin](https://github.com/wuruofan/weread.koplugin) |
