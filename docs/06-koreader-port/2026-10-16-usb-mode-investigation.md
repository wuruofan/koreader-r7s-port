# USB 模式调查：能否替代 WiFi 传文件 / 起 shell（2026-10-16）

结论：**不能，USB 保持 MTP 现状，传输走 WiFi。**
依据全部来自 `p4_boot6.bin` 内核镜像与 `p5_rootfs.bin` 根文件系统实证。

> ⚠️ **2026-10-19 运行时修正（结论不变，理由要改）**
>
> 本文全部依据是镜像 `strings`，不是运行时状态。10-19 在设备上核对后，两条要改：
>
> | 本文说法 | 运行时实测 |
> |---|---|
> | §二"无 ADB（`f_adb`/`android.c` 未出现）⇒ USB shell 不可行" | `/config/usb_gadget/g1/functions/ffs.adb` **存在**，`/sys/class/android_usb/android0` 类也存在 ⇒ **内核这一关是通的** |
> | §三"`start_mtp.sh` 写 `/sys/class/android_usb/android0/functions` 是开关写入点" | 该节点**不存在**；`android0/` 下只有 `f_audio_source` `f_midi` `power` `state(=CONFIGURED)` ⇒ 真实切换入口在 **configfs**（`/config/usb_gadget/g1`），不在 sysfs |
>
> **ADB 仍然不可行，但原因换了**：内核有 `ffs.adb`，可没有 `adbd` 用户态 daemon
> （`which adbd` 空，`/sbin` `/usr/bin` `/system/bin` `/opt` 均无），且 `ffs.adb/`
> 下没有任何 `ep*` 文件 —— 说明它从未被 enable。Android 的 `adbd` 依赖 bionic，
> 跑不进这个 glibc/Qtopia 环境；自己实现 ADB 协议栈不值得。
>
> **mass_storage 仍然可用，而且比这里原先写的更有价值（10-19 二次修正）**：
> 内核符号表里有 `mass_storagemod_init`/`_exit`，configfs 里
> `mkdir .../functions/mass_storage.0` 成功、`lun.0/` 下 `file ro removable cdrom
> nofua inquiry_string` 属性齐全，创建后删除 gadget 仍绑定在
> `5100000.udc-controller` ⇒ **纯内核通道，不需要任何用户态进程**。
> 所以"系统起不来时改不了 gadget 配置"这句要限定：起不来的是**用户态**，
> 只要内核活着、且切换动作由启动脚本在 `exec` 之前做，mass_storage 就能生效。
> 它不替代日常传文件（MTP 更顺手），但它是**第 3 档故障（Qtopia 被我们的
> `/user` 脚本拖死）唯一还能用的入口**。方案见
> `docs/02-device/2026-10-19-offline-rescue-channels.md` §5.2。
>
> 完整核对与替代兜底见 `docs/06-koreader-port/2026-10-19-selector-redirect-options.md` §8。


---

## 一、问题

部署需要把 81MB 的 `dist/koreader/` 送到设备 `/opt/koreader/`。
WiFi 传输已验证可用（HTTP 80 + FTP 21，设备有 busybox `wget`/`tar`）。
本节回答：USB 能不能做得更好 —— 比如插线直接拷文件，或插线起个 shell。

## 二、内核实际编译了哪些 USB gadget function

从 `p4_boot6.bin` 抓 `drivers/usb/gadget/function/*.c` 与相关字符串：

| function | 源文件 | 用途 | 结论 |
|---|---|---|---|
| `f_accessory` | `f_accessory.c` | Android Accessory（AOA） | 与传文件无关 |
| `f_fs` | `f_fs.c` | FunctionFS（用户态自定义 function） | 需用户态实现，无现成 |
| `f_mass_storage` | `f_mass_storage.c` | U 盘模式 | **编译了，但原厂未启用** |
| `f_mtp` | `f_mtp`（字符串 `mtp_usb`） | MTP | **原厂当前启用的就是这个** |
| configfs | `configfs.c` | `gadget` 配置框架 | 存在，可写 |

**没有编译的（关键否定）**：

- **无 RNDIS**（`f_rndis` / `f_subset` 未出现）→ USB 当网卡**不可行**
- **无 ECM / NCM / CDC-ETHER** → 同上
- **无 ADB**（`f_adb` / `android.c` 未出现）→ USB shell **不可行**
- **无 Serial / ACM / SerialFunction** → 也没有串口 shell

即：**USB 想当网卡或当 shell 这两条路，内核层面就堵死了**，不是配置问题，是要重编内核。

## 三、`usbenable` 是死文件

`/opt/script/usbenable` 存在，但它是 **MIPS 架构**二进制，设备是 ARM。
执行只会 `Exec format error` —— 跨架构遗留文件，无任何作用。

原厂真正控制 USB 模式的是 `start_mtp.sh`：

```sh
echo mtp > /sys/class/android_usb/android0/functions
```

即 `/sys/class/android_usb/android0/functions` 是开关写入点，
当前写的是 `mtp`。理论可写 `mass_storage`，但见下节风险。

## 四、`f_mass_storage` 虽然编译了，但不建议启用

- **遮蔽风险**：mass_storage 会把某个块设备整个让渡给主机。
  要传文件到 `/opt`，得让渡包含 `/opt` 的分区 —— 主机挂载后设备侧就不能再写，
  反过来设备在用时主机挂载会缓存不一致，可能损坏文件系统。
- **要指定 LUN 文件**：若让渡单个文件镜像（LUN file），还得先在设备侧造出
  一个 81MB 的镜像文件、挂 loop、拷进去 —— 绕一圈，不如直接 WiFi 传。
- **macOS 不原生支持 MTP**，同理 mass_storage 是块设备，macOS 能挂，
  但代价是上面两条。

## 五、现状 MTP 的可用性

- MTP 根目录是 `/user`（`start_mtp_server.sh`：`MTP_ROOT_DIR=/user, MTP_MODEL=R7`）
- 部署目标是 `/opt/koreader/`，**MTP 根不在 `/opt`，MTP 拷不到目标位置**
- macOS 原生 Finder 不支持 MTP，需第三方（openmtp / macfuse）

两条叠加：**MTP 既够不着 `/opt`，在 macOS 上又不好用**，维持现状即可，不投入。
（macOS 侧用 OpenMTP / Android File Transfer 可解第二条；第一条另见下方 10-19 补注。）

## 六、结论与选型

| 通道 | 可行性 | 结论 |
|---|---|---|
| USB → 网卡（RNDIS/ECM） | 内核未编译 | ❌ 否决 |
| USB → shell（ADB/Serial） | 内核未编译 | ❌ 否决 |
| USB → mass_storage | 内核有，但遮蔽 `/opt` 所在分区 + 需造 LUN 镜像 | ❌ 不划算 |
| USB → MTP（现状） | 根是 `/user`，够不着 `/opt`；macOS 不原生支持 | ⚠️ 维持，不投入 |
| **WiFi（HTTP/FTP）** | 设备屏显 IP + busybox `wget`/`tar`，已验证 | ✅ **采用** |

**部署走 WiFi**：设备开「WiFi 传输」→ 屏幕显示当前 IP → Mac 起
`python3 -m http.server` → 设备 `wget` + `tar xzf` → 跑 `deploy.sh`。
不需要扫描发现（IP 照屏显填即可），也不需要动 USB 配置。

## 七、证据出处

| 事实 | 命令 / 出处 |
|---|---|
| gadget function 编译清单 | `strings p4_boot6.bin \| grep -E 'f_(accessory\|fs\|mass_storage\|mtp)\|configfs'` |
| `f_mass_storage.c` 在内核 | `strings p4_boot6.bin \| grep f_mass_storage.c` |
| 无 RNDIS / ECM / ADB | `strings p4_boot6.bin \| grep -iE 'rndis\|f_ecm\|android_usb.*adb'` → 无 |
| `usbenable` 是 MIPS | `file` / `head -c 20` magic `7f 45 4c 46 ... 02 00 08 00`（e_machine=8=MIPS） |
| MTP 根与型号 | `debugfs -R "cat /opt_orig/script/start_mtp_server.sh" p5_rootfs.bin` |
| MTP 开关写入点 | `debugfs -R "cat /opt_orig/script/start_mtp.sh" p5_rootfs.bin` |

## 八、10-19 补注：MTP 的价值取决于代码放哪

§五 那句"MTP 够不着 `/opt` 所以没用"，只在**启动逻辑写在 `/opt`** 时成立。

10-19 实测：`/overlay` 是独立分区 `mmcblk0p10`（488 MB ext4 rw），`/opt` 是它
的 overlay merge；而 MTP 根目录正是 `/user`（`mmcblk0p1`，27 GB）。

⇒ 只要把启动逻辑放到 `/user/r7s_boot.sh`，`/opt/script/startqpe` 只留
`. /user/r7s_boot.sh` + `exec 原厂` 两行，**MTP 立刻变成一条能改代码的救援通道**，
不需要 mass_storage，也不需要 ADB。

USB 侧另外两条运行时修正（`ffs.adb` 在、`adbd` 不在、`android0/functions`
节点根本不存在）见本文顶部修正块。
