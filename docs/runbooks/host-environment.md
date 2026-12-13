# 在哪台电脑上跑这套流程（宿主环境）

> 对应命令：`python3 tools/r7s_install.py --stock --host <IP>`
>
> 结论先说：**装机的完整流程只在 macOS 上真机跑通过**。Linux 等价，Windows 要靠
> Git Bash / WSL / 虚拟机之一，而其中有一个组合会**静默半失败**——能拿到 root，
> 但文件拉不回来。下面把每一处依赖和它的失败形态列清楚。

## 这不是「装了 Python 就能跑」

工具主体是纯 Python（socket、ftplib、urllib），但装机时会调用两个 shell 脚本，
还会用到 FTP 的主动模式。这三件事决定了宿主环境能不能用。

| 依赖 | 用在哪 | 代码位置 | macOS | Linux | Windows |
|---|---|---|---|---|---|
| `sh` | 调 `make-dist.sh` 打包、调 `weread-fetch.sh` 取插件 | `tools/r7s_install.py:728`、`:677` | 有 | 有 | 没有（要 Git Bash 或 WSL） |
| `curl` | 下载 KOReader 官方包与插件 | `build/r7s/make-dist.sh:39`、`weread-fetch.sh:129` | 有 | 一般有 | Win10 起自带 `curl.exe` |
| `shasum -a 256` | 核对官方包与插件摘要 | `make-dist.sh:44`、`weread-fetch.sh:93` | 有（Perl） | 一般有 | 要 Perl；Git Bash 通常带 |
| `unzip` | 解官方包、列插件包内容 | `make-dist.sh:72`、`weread-fetch.sh:165` | 有 | 可能要装 | 要另装 |
| `tar czf` | 把暂存目录打成 tar 推给设备 | `tools/r7s_install.py:799` | 有 | 有 | Win10 起自带 `tar.exe`（bsdtar） |
| 主动模式 FTP | 厂商 `pure-ftpd` 关掉了被动模式 | 装机、备份、注入回读都走它 | 可用 | 可用 | 见下面「网络前提」 |
| `route` / `ifconfig` / `arp` | `tools/r7s_find.py` 自动找设备 | `tools/r7s_find.py:63`、`:73`、`:128` | 可用 | 部分可用 | 命令不存在 |

最后一行不是硬阻塞：找不到设备就用 `--host <IP>`，屏幕上的「WiFi 传输」会直接显示 IP。

自检一行：

```bash
command -v sh curl unzip shasum tar python3
```

缺哪个补哪个。`r7s_update.py gates` 里的 `boot-sim` 和 `port-dryrun` 两道闸门也依赖
`sh`（`tools/r7s_boot_sim.py:297`、`tools/r7s_apply_dryrun.py:137`），所以 Windows 原生
跑不完全套闸门；CI 在 Ubuntu 上跑，公开仓的绿不代表本机能跑。

## 网络前提：设备要能连回你的电脑

这一条比工具链更容易踩。厂商 `pure-ftpd` 禁用被动模式（`PASV` 返回 425），所以客户端
必须用主动模式，数据连接的方向是**设备连回电脑**。

Python 把哪个地址告诉设备？`ftplib.makeport()`：

```python
host = self.sock.getsockname()[0]   # 控制连接的本机地址
```

也就是说，电脑必须有一个**设备能直接连到**的地址。这一条直接排除两类环境：

- **NAT 后面的虚拟机**（VirtualBox / VMware / UTM 的默认网络模式）：虚拟机地址是
  `10.0.2.x` 之类的内部地址，设备连不过来。
- **WSL2 的默认 NAT**：同上，`172.x`。

失败形态不是报错，而是「注入成功、拿到 root，但注入结果和文件拉不回来」。查的时候
很容易误判成设备侧的问题。

## Linux 虚拟机能用，但网络必须是桥接

| 网络模式 | 能不能用 | 说明 |
|---|---|---|
| 桥接（bridged） | **能** | 虚拟机从你的路由器直接拿一个和电脑、设备同网段的地址，设备能连回来 |
| NAT（多数虚拟机的默认） | 不能 | 主动模式下设备连不回来，FTP 那半条腿断掉 |
| Host-only | 不能 | 同上，设备根本不在这个网段 |
| macvlan / 物理网桥 | 能 | 效果等同桥接 |

主机如果走 Wi-Fi，部分虚拟机（VirtualBox 尤其）对无线网卡的桥接支持不稳，表现为虚拟机拿不到
与设备同网段的地址，或者能 ping 通但设备连不回来。这种情况下换 VMware / UTM / 平行桌面，
或者给主机接一根网线，比调虚拟机网络省事。

桥接是否真的生效，别猜，两个方向各测一次：

```bash
# ① 虚拟机拿到了同网段地址（不是 10.0.2.x / 172.x）
ip -4 addr show

# ② 虚拟机起一个端口，从设备上访问它
python3 -m http.server 8000
# 设备上（telnet 2323 进去，或 python3 tools/r7s_shell.py --exec）
wget -O- http://<虚拟机IP>:8000/ | head -3
```

第 ② 步通了，主动模式 FTP 才有戏；不通就换桥接，别急着装机。

## Windows 的几种组合

判断标准只有一个：**设备能不能主动连到你的电脑上某个端口**。工具链齐不齐是次要问题。

| 方案 | 工具链 | 设备能不能连回来 | 结论 |
|---|---|---|---|
| Git Bash + 补 `unzip`/`shasum` | 齐（确认 `shasum`、`unzip` 存在） | 能，用的就是主机网卡的真地址 | 最省事的一条；Windows 防火墙要放行 `python.exe` 的入站 |
| WSL2 默认（NAT） | 齐 | 不能，地址是 `172.x` | **不要用**：注入能通、root 能拿、文件拉不回 |
| WSL2 `networkingMode=mirrored` | 齐 | 能，但**仍受 Windows 防火墙约束** | 可行。前置：Windows 11 22H2（build 22621+）、WSL 2.0.0+ |
| WSL1 | 齐 | 能，直接共用主机的网络栈 | 可行，但 WSL1 是旧架构，没有 systemd |
| Linux 虚拟机 + 桥接 | 齐 | 能，虚拟机自己拿一个同网段地址 | 可行；好处是流量走虚拟交换机，**不经过 Windows 防火墙** |
| Linux 虚拟机 + NAT | 齐 | 不能，`10.0.2.x` | 不行 |
| WSL2 `networkingMode=bridged` | — | — | 不要用，这个模式在 WSL 2.4.5 起已弃用 |

所以「虚拟机不如 WSL」这个判断只在一种情况下成立：你有 Windows 11 22H2 以上、愿意开
mirrored、并且接受 Windows 防火墙仍管着 Linux 的监听端口。反过来说，桥接虚拟机有一个
WSL 给不了的好处——它的入站连接不经过 Windows 防火墙，少一个排查面。

先确认自己在哪个模式，别猜：

```powershell
wsl --version                 # 看 WSL 版本，mirrored 需要 2.0.0+
winver                        # 看 Windows 版本，mirrored 需要 22H2（22621+）
```

```bash
# 在 WSL 里
ip -4 addr show              # 172.x / 10.x ⇒ 还是 NAT；看到你 Windows 的 LAN 地址 ⇒ 已 mirrored
```

镜像网络模式写在 `%UserProfile%\.wslconfig`：

```ini
[wsl2]
networkingMode=mirrored
```

改完 `wsl --shutdown` 再进。注意 mirrored 模式下 Windows 防火墙依然生效，设备连过来的
那个端口要放行；出问题先看 Windows 防火墙，不要先怀疑设备。

## 建议

- **第一次装机**（`--stock`，会改引导位）用 macOS 或 Linux。这条路径本身就有「设备可能
  起不来」的风险，再叠一层没验证过的宿主环境，出问题时分不清是哪一层的问题。
- **已经装过、2323 通了的设备**，Windows 上做日常维护是够的：`tools/r7s_shell.py` 和
  `tools/r7s_backup.py` 是纯 Python，显式给 `--host` 即可，不碰 `sh`，也不碰
  `r7s_find.py`。
- **只有 Windows、又必须装机**：优先级从轻到重是 ①Git Bash 补齐 `unzip`/`shasum`
  ②Win11 22H2+ 开 WSL2 mirrored ③WSL1 ④桥接的 Linux 虚拟机。虚拟机最重，但它的入站
  连接不过 Windows 防火墙，排查时少一个变量；WSL2 的默认 NAT 与已弃用的 bridged 模式
  都不要用。四种组合都没有实测过。

## 这篇文档的状态

上面对 Windows 的判断**全部来自读代码和 CPython 源码，没有在 Windows 上实测过**
（维护者手上没有 Windows 机器）。Linux 虚拟机与 WSL 两种组合同样未实测。

哪天真在 Windows 或虚拟机里跑通了，请把那一节的「未验证」删掉，写上日期、发行版版本和
实际卡住的地方。在那之前，别把这里当成「已验证可用」的依据。
