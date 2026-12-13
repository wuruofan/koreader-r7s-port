---
title: 装机向导
layout: default
# ⚠️ **必须写在这里**：全局 `_config.yml` 的 `permalink` 只管 **posts**，
#    **对页面无效** ⇒ 页面 URL 会由源路径决定（site/index.md ⇒ /site/）。
#    写在这里才落在站点根 ⇒ https://wuruofan.github.io/koreader-r7s-port/
permalink: /
---

<style>
/* 风险提示框 —— minima 主题没有 .notice 这套类。
   不写样式的话，页面上最重要的那几段提示会和正文长得一模一样（2026-12-13 补）。 */
.notice {
  margin: 1.1em 0;
  padding: 0.85em 1.05em;
  border-left: 4px solid #3b7dd8;
  border-radius: 3px;
  background: #f1f6fc;
}
.notice.warn {
  border-left-color: #d9534f;
  background: #fdf2f1;
}
.notice p:first-child { margin-top: 0; }
.notice p:last-child { margin-bottom: 0; }
@media (prefers-color-scheme: dark) {
  .notice { background: #14213a; }
  .notice.warn { background: #2d1719; }
}
</style>

# 国文 R7s 装机向导

> 这一页是给**第一次装**的人看的：一步一步，每一步都有「做完了长什么样」。
> 只想要命令 ⇒ 看 [README](https://github.com/wuruofan/koreader-r7s-port#快速开始新用户看这里)。

<div class="notice">
<strong>全程约 30–45 分钟，其中两次要人在设备旁边。</strong>
装完这台设备会：开机自动联网、开机自动进 KOReader。
<br>
<b>那条「从原厂状态一条命令装完」的路径还没在真正的原厂设备上整机验过</b>
⇒ 第 3 步之前请先读一下上面的风险提示。
</div>

<div class="notice warn">
<strong>先把风险说清楚：</strong>这条路会替换设备的开机引导文件。换坏了，设备开机
<b>既没有网络也没有界面</b>，而 USB 口只能当 U 盘用，给不了命令行 ⇒ 只能有人到设备
跟前处理。第 2 步的快照就是为这一步准备的安全网，<b>别跳</b>。
</div>

## 准备

| 需要 | 说明 |
|---|---|
| 一台国文 R7s | 型号 `epd78a`，屏幕背面或包装上能看到 |
| 一台电脑 | Windows / macOS / Linux 都要能跑 **Python 3.8+** |
| 同一个 WiFi | 电脑和设备连**同一个**路由器或热点 |
| 一个下午 | 大部分时间在等下载 |

---

## 第 1 步 · 在设备上：连 WiFi，开「WiFi 传输」

**这一步必须人做，脚本代替不了。**

1. 长按电源键开机，等原厂界面（Qtopia）起来。
2. 在原厂界面里**连上你的 WiFi**。
3. 打开**「WiFi 传输」**（有的固件叫「WiFi 传书」「网络传输」）。
4. **屏幕上会显示这台设备的 IP**，形如 `192.168.1.23` —— **把它记下来**。

<div class="notice warn">
<strong>为什么原厂开机不联网？</strong>不是坏了，是原厂的设计：厂商的引导脚本只有在
<code>mac.txt</code> 不存在时才会碰 WiFi，而这台机器上它存在 ⇒ 那个分支永远不跑。
装完之后就不用管了 —— 网络守护每次开机都会自己把链路拉起来。
</div>

**做完了长什么样**：屏幕上有一行 IP 地址。

---

## 第 2 步 · 在电脑上：先拍一张快照（10 秒）

```bash
# 克隆下来就为这一步（只读，不改设备上的任何东西）
git clone https://github.com/wuruofan/koreader-r7s-port.git
cd koreader-r7s-port
python3 tools/r7s_backup.py --host <刚才记下的IP> --backend http
```

它做三件事：读一遍设备状态；把原厂那个 6 KB 的引导文件拷下来；写一份 `manifest.txt`
（里面有实测 md5 和**万一设备起不来时怎么放回去**的命令）。

<div class="notice warn">
<strong>为什么必须排在装机前面：</strong>
下一步会替换 <code>/opt/script/startqpe</code> —— 那是开机脚本的最后一行，
也是唯一会启动 telnetd 的文件。它坏了，设备开机既没网络也没界面，而 USB 口
只能当 U 盘用，给不了命令行 ⇒ 只能有人到设备跟前。<b>这份快照请留在电脑上</b>：
设备起不来的时候，恰好就是你读不到设备里东西的时候。
</div>

**做完了长什么样**：屏幕上打印一段 `state: factory`（或 `modified`，说明这台机器
以前被改过），当前目录多出 `r7s-backup-<日期>/`。

---

## 第 3 步 · 在电脑上：跑一条命令

<div class="notice warn">
<strong>先说清这条路的风险等级：</strong>下面这条 <code>--stock</code> 命令（从原厂状态
一条命令装完）<b>从未在一台真正的原厂设备上整机跑通过</b> —— 整条链路只在离线的
「假原厂设备」（厂商 web server + FTP 的本地替身）上验过传输层。
设备参数、显示方向、拿 root 的方式都是真机实测的；但<b>第一次在原厂机上跑它，
风险比在已经装过的设备上跑高</b>。所以第 2 步的快照别跳 —— 它是你的退路。
</div>

<div class="notice warn">
<strong>这一步会顺带装上微信读书插件。</strong>它是第三方插件，微信读书已在
2026-12-03 起封过一批用第三方插件的账号（12-04 官方发了声明）⇒
<b>用不用、用哪个账号，风险自负</b>。
不想要就加 <code>--no-plugin</code>（KOReader 本体照常装）。
</div>

```bash
# ① 建议：先写好维护通道的口令（文件内容就是口令本身）
printf '%s' '你的口令' > /tmp/r7s.pass && chmod 600 /tmp/r7s.pass

# ② 装机（一条命令做完所有事）
python3 tools/r7s_install.py --stock --host <刚才记下的IP> --takeover \
    --backdoor-pass-file /tmp/r7s.pass
```

<div class="notice warn">
<strong>2323 默认没有口令。</strong>加上 <code>--backdoor-pass-file</code> 之后，
口令在<b>装机时</b>就写进设备 ⇒ 它<b>从第一次开机</b>起就要口令，
中间不会出现「无口令 root shell」的窗口。
（口令只在开机时被读一次 ⇒ 装完再补设口令，得<b>重启</b>才生效。）
</div>

这条命令会自己做完所有事：

| 阶段 | 做什么 | 大约多久 |
|---|---|---|
| 0 | 下载官方 KOReader 包（核对 sha256）→ 打成 tar 包推给设备 | 3–8 分钟（41 MB） |
| 1 | 下载微信读书插件（版本与摘要钉在登记表里） | 30 秒 |
| 2 | 应用设备适配（显示 / 触摸 / 前光 / 电源 / 旋转） | 10 秒 |
| 3 | 装 WiFi 守护 + 开机引导 wrapper | 10 秒 |
| 4 | 逐项核对 md5 + 自检 | 30 秒 |

**做完了长什么样**：最后打印一段验收结果，全是 `ok`。

<div class="notice">
<strong>命令找不到设备？</strong>它在网段里找 2323 端口，用设备自报的<b>型号</b>
（<code>epd78a</code>）确认身份 —— 不用任何私有标识。
也可以直接用屏幕上那个 IP：<code>--host &lt;IP&gt;</code>。
</div>

---

## 第 4 步 · 在设备上：重启

**这一步也必须人做。**

| 方式 | 怎么做 | 需要网络吗 |
|---|---|---|
| 软重启 | 设备 shell 里 `sync; /sbin/reboot` | 需要通道还活着 |
| 硬断电 | **长按电源键 ≥6 秒** ⇒ 再短按约 1 秒上电 | **不需要** |

> ⚠️ 硬断电的判据是 `pmu_powkey_off_time = 6000 ms`（**从按下算起**），
> **松手即取消**。屏幕出现「正在充电」界面就是断电成功。
> 长按后**等满约 20 秒**再松手。

**做完了长什么样**：约 20–30 秒后，屏幕上出现 KOReader。

---

## 第 5 步 · 验收（四条判据）

前三条机器就能判，第四条要人眼。

```bash
# 1. telnet 2323 约 20–30 秒内可达
nc -z <设备IP> 2323 && echo OK

# 2. WiFi 守护健康
python3 tools/r7s_shell.py --exec 'cat /user/r7s_net.status'
#    期望：healthy carrier=1 ip=... supp=1 kills=0

# 3. KOReader 起来了、原厂界面没抢屏
python3 tools/r7s_shell.py --exec 'tail -3 /user/r7s_coldboot.log'
#    期望：qp=0 ko=1 own=koreader

# 4. 方向对、墨水屏波形可接受 ← **只能人眼看**
```

**第 4 条**：屏上会有一张标定图（黑块 + 箭头）——
**黑块在左上角、箭头朝上、四周边框完整**。不对的话见
[INSTALL.md §7](https://github.com/wuruofan/koreader-r7s-port/blob/main/INSTALL.md)。

---

## 第 6 步 · 安全收尾（**别跳过**）

| 事项 | 怎么做 |
|---|---|
| **关掉「WiFi 传输」** | 在原厂界面里关掉它 —— 原厂的 FTP / HTTP **无认证**，同网段任何设备都能读写你的阅读器（只有设备**进原厂界面**时才有这个面；进 KOReader 就不启动） |
| **2323 的口令** | 第 3 步带了 `--backdoor-pass-file` 就**跳过这行**；否则在设备上建 `/user/r7s_backdoor.pass` ⇒ **下次重启生效** |
| **或者干脆关掉 2323** | `touch /user/r7s_boot_telnet_off` ⇒ 下次重启后这端口根本不存在 |

> 2323 **默认没有口令** = 一个 root shell。它只在你的 WiFi 网段内可达，
> 但**任何同网段的人都能直接拿到 root**。
> 咖啡厅 / 公司 / 酒店 / 共享热点 = **不要**开着这个通道用这台设备。

**忘了口令怎么办**：KOReader 菜单 →「终端」插件 ⇒ 屏幕上就是一个 root shell，
不要口令、不要网络。详见 [INSTALL.md §8.1](https://github.com/wuruofan/koreader-r7s-port/blob/main/INSTALL.md)。

---

## 卡住了？

| 症状 | 多半是 |
|---|---|
| 设备连不上 | 没连 WiFi / 没开「WiFi 传输」/ 设备睡了（**原厂就是会睡**，按电源键唤醒）/ 不在同一网段 |
| HTTP 注入没反应 | 「WiFi 传输」没开；或注入串里带了空格、`&`、`"` |
| telnet 2323 连不上 | 守护还没起来或正在自愈 ⇒ 看 `/user/r7s_net.status`；**别**手动 down 网卡 |
| 屏幕全黑/全白、方向反了 | 显示路径没合上 ⇒ `python3 tools/r7s_verify.py geom` |
| 墨水残影严重 | 波形被改成了 GC16/GL16 ⇒ 改回 `EINK_CLEAR_MODE`（`/user/r7s_wave_policy`） |
| 点击没反应但屏变了 | 输入独占（grab）开着 ⇒ `KO_DONT_GRAB_INPUT=true` 关闭 |
| 装完还是原厂界面 | `/user/r7s_last_reader` 里没有 `koreader` ⇒ 在开机选择器里选一次 KOReader |

更细的排错 ⇒ [INSTALL.md §9](https://github.com/wuruofan/koreader-r7s-port/blob/main/INSTALL.md)。

---

## 想了解更多

| 想知道的 | 在哪 |
|---|---|
| 设备到底有什么（SoC / 屏幕 / 内核 / 电池） | [设备事实 SPEC](https://github.com/wuruofan/koreader-r7s-port/blob/main/docs/07-hardware/SPEC-device-facts.md) |
| 会撞到的坑（每个都有判据） | [踩坑总账](https://github.com/wuruofan/koreader-r7s-port/blob/main/docs/traps-and-pitfalls.md) |
| 怎么改端口层 / 开机脚本 | [移植文档](https://github.com/wuruofan/koreader-r7s-port/tree/main/docs/06-koreader-port) |
| 维护者怎么干活 | [runbooks](https://github.com/wuruofan/koreader-r7s-port/tree/main/docs/runbooks) |
| 微信读书插件 | [weread.koplugin](https://github.com/wuruofan/weread.koplugin) |
