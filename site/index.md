---
title: 国文 R7s KOReader 装机向导
layout: default
# 页面 URL：全局 `permalink` 只管 posts，对页面无效（site/index.md 会落在 /site/）。
permalink: /
# title 必须写：不写的话 jekyll-seo-tag 会把站点描述拼进 <title>，
# 标签页标题变成「国文 R7s | 把 KOReader 装到国文 R7s 电子书阅读器上：…」。
# 写了 title 之后的副作用是 minima 会把它塞进顶部导航，所以下面用 CSS 把导航藏掉。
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
.notice ul, .notice ol { margin: 0.4em 0 0; padding-left: 1.5em; }
.notice li { margin: 0.35em 0; }

/* 这个站只有一页，minima 的骨架两块都是重复信息：顶部站点名和页脚站点名都叫「国文 R7s」，
   而页面标题已经由下面的 H1 给了，站点描述也已经在 <meta name="description"> 里。
   两块一起藏掉，导航也随顶部一起没了。想恢复就删掉这一行。 */
.site-header, .site-footer { display: none; }
</style>

# 国文 R7s KOReader 装机向导

<div class="notice">
<strong>✅ 本教程会改动的内容</strong>
<ul>
<li>利用原厂上传漏洞拿到 root；</li>
<li>装入 KOReader 和微读插件；</li>
<li>修改原系统的开机引导脚本。</li>
</ul>
<p><strong>❌ 不会动的部分</strong><br>
uboot、内核、分区表、原厂镜像分区等，尽可能保证原系统安全。</p>
</div>

<div class="notice warn">
<strong>⚠️ 风险须知</strong>
<ul>
<li><strong>刷砖风险。</strong>本教程会替换原系统的引导流程，存在变砖可能。作者已经尽力设计了生命通道、熔断机制和 MTP 救援路径，但仍无法完全排除。第二步的快照备份请不要跳过。</li>
<li><strong>调试风险。</strong>软件都有 bug。这套教程会 root 你的设备，改错了同样会导致变砖。</li>
<li><strong>封号风险。</strong>默认会装微读插件。2026 年 12 月起，小红书上能看到第三方插件登录导致微信读书封号的帖子；这个插件近期也被原作者闭源、转为付费。因使用微读插件造成的封号损失，作者不承担责任。不想要的话，装的时候加 <code>--no-plugin</code>。</li>
</ul>
<p><strong>适合谁：</strong>知道装机脚本会改动系统里的哪些部分、会用 AI 工具辅助安装和排错的人。继续往下读，就默认你已知晓以上风险。</p>
</div>

<div class="notice">
<strong>❗ 免责声明</strong>
<p>本教程仅用于开发学习，漏洞发掘仅用于开发测试，属个人兴趣研究，不对任何设备的安全性做承诺。本仓库涉及的任何脚本不得用于商业牟利。</p>
</div>

## 准备

| 需要          | 说明                                                 |
| ------------- | ---------------------------------------------------- |
| 一台国文 R7s  | 型号 `epd78a`，屏幕背面或包装上能看到                |
| 一台电脑      | macOS 或 Linux，要能跑 Python 3.8 以上。Windows 见下 |
| 同一个 WiFi   | 电脑和设备连同一个路由器或热点                       |
| 30 到 45 分钟 | 大部分时间在等下载                                   |

⚠️注意：
Windows 没验证过，请务必使用 AI 工具进行分析，实际调试。装机过程要调用 <code>sh</code> 脚本，还要用主动模式的 FTP（数据连接由设备连回电脑）。环境没配好时不会报错，只会表现成「能拿到 root，文件传不回来」。具体要求、以及怎么判断自己处在哪种网络模式，见 <a href="https://github.com/wuruofan/koreader-r7s-port/blob/main/docs/runbooks/host-environment.md">docs/runbooks/host-environment.md</a>。

---

## 第一步：设备连上 WiFi，打开「WiFi 传书」

这一步只能在设备上手动做，脚本代替不了。

1. 长按电源键开机，等原厂界面（Qtopia）起来。
2. 在原厂界面里连上你的 WiFi。
3. 打开「WiFi 传书」。有的固件把它叫「WiFi 传输」或「网络传输」。
4. 屏幕上会显示这台设备的 IP，形如 `192.168.1.23`，记下来。

原厂开机不联网不是坏了，是设计如此：厂商的引导脚本只在 `mac.txt` 不存在时才去碰 WiFi，而这台机器上那个文件是存在的，所以那段代码永远跑不到。装完就不用管了——网络守护每次开机都会自己把网络连起来。

做完之后，屏幕上会显示一行 IP 地址。

---

## 第二步：备份设备快照

这一步在电脑上做，不用插 USB。备份走的是 WiFi：先在设备上跑几条只读命令，再从「WiFi 传书」开出来的 FTP 把文件拉回电脑。第一步里那个功能一直开着就行。

```bash
# 克隆下来主要就为这一步（只读，不改设备上的任何东西）
git clone https://github.com/wuruofan/koreader-r7s-port.git
cd koreader-r7s-port
python3 tools/r7s_backup.py --host <刚才记下的IP> --backend http
```

它只做三件事：读一遍设备状态，把原厂那个 6 KB 的引导文件拷到电脑上，再写一份 `manifest.txt`，记下实测 md5 和「万一设备起不来怎么放回去」的命令。

为什么排在装机前面：第三步要替换 `/opt/script/startqpe`，它是开机脚本的最后一行，也是唯一会启动 telnetd 的文件。这个文件坏了，开机既没有网络也没有界面，只能有人到设备跟前。所以快照要留在电脑上——设备起不来的时候，恰好也是你读不到设备里任何东西的时候。

做完之后，屏幕上会打出 `state: factory`（如果打的是 `modified`，说明这台机器以前被改过），当前目录下多出一个 `r7s-backup-<日期>/`。

---

## 第三步：运行一键安装脚本

这一步在电脑上做。

<div class="notice warn">
<strong>请务必注意</strong>
<ol>
<li><strong>一键安装的第一步（破解拿 root）没有在真机上重新验证过。</strong>维护者的机器早就 root 过了，回不到原厂状态，所以这条链路只在离线的「假原厂设备」上验过传输层。</li>
<li><strong>root 漏洞基于原厂系统 V7.4。</strong>更旧的固件理论上也有同样的「WiFi 传书」功能，但没有确认过。这个漏洞同型号每台机器都有，所以只用在自己的设备上。</li>
<li><strong>默认会装 KOReader 微读插件。</strong>第三方插件，2026 年 12 月起有账号因此被封；不想要就加 <code>--no-plugin</code>，KOReader 本体照常装。</li>
</ol>
</div>

装机就是这么一条命令：

```bash
python3 tools/r7s_install.py --stock --host <刚才记下的IP> --takeover
```

它会依次做完五个阶段（3 到 9 分钟，大半时间在等下载）：

| 阶段 | 做什么                                                   | 大约多久          |
| ---- | -------------------------------------------------------- | ----------------- |
| 0    | 下载官方 KOReader 包（核对 sha256），打成 tar 包推给设备 | 3–8 分钟（41 MB） |
| 1    | 下载微信读书插件（版本与摘要钉在登记表里）               | 30 秒             |
| 2    | 应用设备适配（显示、触摸、前光、电源、旋转）             | 10 秒             |
| 3    | 装网络守护和开机引导 wrapper                             | 10 秒             |
| 4    | 逐项核对 md5，跑自检                                     | 30 秒             |

做完之后，屏幕上会打出一段验收结果，全是 `ok`。找不到设备也没关系：它会自己在网段里扫 2323 端口，再用设备自报的型号 `epd78a` 认身份，不依赖任何私有标识。

### 可选：给维护通道加个口令

2323 默认没有口令，等于局域网里挂着一个免口令的 root shell。共享网络、宿舍、公司这类环境建议设上；自家网络可以先跳过——第六步也能补设，代价是要多重启一次。

最省事的是直接写在命令后面：

```bash
python3 tools/r7s_install.py --stock --host <刚才记下的IP> --takeover \
    --backdoor-pass '你的口令'
```

麻烦的地方在于：这几十秒里，口令会出现在本机的 `ps` 输出里。介意的话，换个方式，先写进文件：

```bash
printf '%s' '你的口令' > /tmp/r7s.pass && chmod 600 /tmp/r7s.pass
python3 tools/r7s_install.py --stock --host <刚才记下的IP> --takeover \
    --backdoor-pass-file /tmp/r7s.pass
```

---

## 第四步：重启设备

这一步同样只能在设备上做。

| 方式   | 怎么做                                 | 需要网络吗     |
| ------ | -------------------------------------- | -------------- |
| 软重启 | 设备 shell 里 `sync; /sbin/reboot`     | 需要通道还活着 |
| 硬断电 | 长按电源键 6 秒以上，再短按约 1 秒上电 | 不需要         |

硬断电能不能成，看的是 `pmu_powkey_off_time = 6000 ms`：从按下开始计时，中途松手就取消。按住到屏幕出现关机提示（约 4 秒），再继续按住 2 秒左右；松手之后等满 20 秒，关机才算走完。插着线时屏幕会停在「正在充电」的电池界面，那是断电成功的标志，不是还在开机。

做完之后，大约 20 到 30 秒，屏幕上出现 KOReader。

---

## 第五步：验收

前三项用命令就能判断，第四项只能上眼看屏幕。

```bash
# 1. telnet 2323 在 20 到 30 秒内可达
nc -z <设备IP> 2323 && echo OK

# 2. 网络守护健康
python3 tools/r7s_shell.py --exec 'cat /user/r7s_net.status'
#    期望：healthy carrier=1 ip=... supp=1 kills=0

# 3. KOReader 起来了，原厂界面没抢屏
python3 tools/r7s_shell.py --exec 'tail -3 /user/r7s_coldboot.log'
#    期望：qp=0 ko=1 own=koreader
```

第四项看屏幕：装完第一次开机会画一张标定图（黑块和箭头），黑块应该在左上角，箭头朝上，四周边框完整。想让它重画一遍，跑 `R7S_HOST=<设备IP> python3 tools/r7s_verify.py calib`。不对的话看 [INSTALL.md §7](https://github.com/wuruofan/koreader-r7s-port/blob/main/INSTALL.md#7-显示方向校准首次必做)。

---

## 第六步：安全收尾

| 事项              | 怎么做                                                                                                                                      |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
| 关掉「WiFi 传书」 | 在原厂界面里关掉。原厂的 FTP 和 HTTP 没有认证，同网段任何设备都能读写你的阅读器；这个入口只在进原厂界面时才开着，进了 KOReader 就不启动     |
| 给 2323 设口令    | 第三步带了 `--backdoor-pass` 或 `--backdoor-pass-file` 就跳过这一行；否则在设备上建 `/user/r7s_backdoor.pass`（内容就是口令），下次重启生效 |
| 或者干脆关掉 2323 | `touch /user/r7s_boot_telnet_off`，下次重启后这个端口就不存在了                                                                             |

2323 默认没有口令，等于一个 root shell。它只在你的 WiFi 网段内可达，但同网段任何人都能直接拿到 root。咖啡厅、公司、酒店、共享热点这类环境，不要开着这个通道用这台设备。

忘了口令也不是死局：KOReader 菜单里的「终端」插件打开就是 root shell，不要口令也不要网络。
详见 [INSTALL.md §8.1](https://github.com/wuruofan/koreader-r7s-port/blob/main/INSTALL.md)。

---

## 卡住了

| 症状                     | 多半是                                                                                 |
| ------------------------ | -------------------------------------------------------------------------------------- |
| 设备连不上               | 没连 WiFi，没开「WiFi 传书」，设备睡了（原厂就是会睡，按电源键唤醒），或者不在同一网段 |
| HTTP 注入没反应          | 「WiFi 传书」没开；或者注入串里带了空格、`&`、`"`                                      |
| telnet 2323 连不上       | 守护还没起来，或者正在自愈。看 `/user/r7s_net.status`，别手动 down 网卡                |
| 屏幕全黑、全白，方向反了 | 显示路径没合上，跑 `python3 tools/r7s_verify.py geom`                                  |
| 墨水残影严重             | 波形被改成了 GC16 或 GL16，改回 `EINK_CLEAR_MODE`（`/user/r7s_wave_policy`）           |
| 点击没反应但屏变了       | 输入独占（grab）开着，用 `KO_DONT_GRAB_INPUT=true` 关掉                                |
| 装完还是原厂界面         | `/user/r7s_last_reader` 里没有 `koreader`，在开机选择器里选一次 KOReader               |

更细的排错见 [INSTALL.md §9](https://github.com/wuruofan/koreader-r7s-port/blob/main/INSTALL.md)。

---

## 想了解更多

请阅读公开仓库 [README](https://github.com/wuruofan/koreader-r7s-port#快速开始) 。


| 想知道的                                | 去哪看                                                                                                    |
| --------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| 设备到底有什么（SoC、屏幕、内核、电池） | [设备事实](https://github.com/wuruofan/koreader-r7s-port/blob/main/docs/07-hardware/SPEC-device-facts.md) |
| 会撞到哪些坑（每个都写了怎么判断）      | [踩坑总账](https://github.com/wuruofan/koreader-r7s-port/blob/main/docs/traps-and-pitfalls.md)            |
| 怎么改端口层和开机脚本                  | [移植文档](https://github.com/wuruofan/koreader-r7s-port/tree/main/docs/06-koreader-port)                 |
| 维护者平时怎么干活                      | [runbooks](https://github.com/wuruofan/koreader-r7s-port/tree/main/docs/runbooks)                         |
| 微信读书插件                            | [weread.koplugin](https://github.com/wuruofan/weread.koplugin)                                            |
