#!/bin/sh
# busybox telnetd 的 **login 程序** —— 校验口令后才给 shell。
#
# 用法：/user/r7s_backdoor.pass 里放口令（chmod 600），wrapper 会把 telnetd 的
#       `-l` 参数从 /bin/sh 换成这个脚本。
#
# 为什么需要它：busybox telnetd 的 `-l /bin/sh` 会**直接**给出一个 root shell，
# 不做任何口令校验 ⇒ 任何同网段的人都能拿到 root。加了这个脚本之后，
# telnetd 仍然用它当 login 程序，但它先问口令、对不上就退出。
#
# ⚠️ 2026-12-06 真机实测（备用端口 2324，2323 未动）的三条事实：
#
#   ① busybox 1.18.3 的 telnetd 用 `-l` 时**直接 exec login 程序**，
#      **不问用户名、不把用户名喂进来** ⇒ 客户端连上后看到的第一行就是
#      这个脚本自己打印的 `Password: `。
#   ② 口令**会被 tty 回显**（telnetd 给 session 分配了 pty）⇒ 不关 echo 的话，
#      口令会明文出现在屏幕上，也会留在任何录到会话的日志里 ⇒ 必须 `stty -echo`。
#   ③ 口令不对时，本脚本打印 `Login incorrect` 并退出，telnetd 随即断开连接。
#
#   兜底：口令文件不存在 ⇒ 直接 `exec /bin/sh`（**不把人锁死在门外**）。
PASS_FILE="${R7S_BACKDOOR_PASS:-/user/r7s_backdoor.pass}"

# 没有口令文件 ⇒ 退化成原来的行为（直接给 shell），避免把设备锁死
[ -r "$PASS_FILE" ] || exec /bin/sh

printf 'Password: '
stty -echo 2>/dev/null
IFS= read -r _pw
stty echo 2>/dev/null
printf '\n'

_expected="$(cat "$PASS_FILE" 2>/dev/null)"
if [ -n "$_expected" ] && [ "$_pw" = "$_expected" ]; then
    exec /bin/sh
fi

echo 'Login incorrect'
exit 1
