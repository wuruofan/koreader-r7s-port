#!/usr/bin/env python3
"""Replay the real boot wrapper in a sandbox and check ordering invariants.

Why this exists
---------------
The device has exactly one life channel: telnet 2323 over wlan0. There is no
flash/FEL recovery path, so a boot change that takes wlan0 down before the link
is rebuilt means a human has to walk over and power-cycle the board. That has
already happened once (2026-10-18).

`tools/r7s_chooser_check.sh` checks the wrapper's *structure* (syntax, dispatch,
fuse, "exec is last"). It does not answer the question that matters before a
reboot:

    In what order do side effects happen, and is the life channel guaranteed
    to be up before anything that could take it down?

So this tool does not model the wrapper -- models drift from code. It takes the
**real script text**, rewrites every absolute path to point into a throwaway
sandbox, replaces the small set of external commands with stubs that record what
they were asked to do, and executes it. The trace is then the truth about that
script.

Nothing here talks to the device. No real network command is ever run.

Two kinds of assertions come out of a run, and they answer different questions:

    I1-I5   safety    -- whatever we did, we did it without cutting the link
    D1-D3   dispatch  -- for the state this boot started from, we did the
                        *right* thing (dialog? which guard mode? which reader?)

Both are graded. Safety alone is not enough: a wrapper that ignored
`/user/r7s_last_reader` entirely would pass every I-assertion and still be
wrong. Dispatch alone is not enough either: it says nothing about ordering.
Scenarios without a dispatch expectation pass on the I-assertions only.

Usage:
    python3 tools/r7s_boot_sim.py                  # all scenarios + invariants
    python3 tools/r7s_boot_sim.py --trace C        # one scenario, full trace
    python3 tools/r7s_boot_sim.py --script PATH    # simulate another wrapper
    python3 tools/r7s_boot_sim.py --json
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_WRAPPER = os.path.join(ROOT, "build", "r7s", "startqpe-wrapper.sh")

# The sandbox's fake boot_id. The cross-reboot link fuse uses it to tell
# "a new boot" from "the same boot, wrapper re-run" -- so the scenarios need
# a stable value they can put into the state file themselves.
SIM_BOOT_ID = "11111111-2222-3333-4444-555555555555"

# Every absolute path the wrapper touches, mapped into the sandbox. Order
# matters: longer prefixes first so /opt/script/x does not get eaten by /opt.
PATH_MAP = [
    ("/usr/bin/setsid", "/bin/setsid"),
    ("/sbin/telnetd", "/bin/telnetd"),
    ("/opt/script/startqpe_guowen_v6", "/bin/factory"),
    # The MTP responder. The wrapper starts it in life mode so that a human
    # can still edit /user over USB (the MTP root). It must be a stub: the
    # real one is a vendor binary on the device.
    ("/opt/script/start_mtp_server.sh", "/bin/start_mtp_server"),
    ("/opt/script/ins_wifi_mod", "/bin/ins_wifi_mod"),
    ("/opt/script/run_wpa_supplicant", "/bin/run_wpa_supplicant"),
    ("/opt/script/dhcp.sh", "/bin/dhcp.sh"),
    ("/bin/get_epd_update_type", "/bin/get_epd_update_type"),
    ("/opt/image", "/opt/image"),
    # The wrapper's stray-KOReader sweep globs /proc/[0-9]*. That is a *glob*,
    # not a path, so it has to be rewritten as literal text or the sandbox
    # would enumerate the **host's** /proc and kill host processes.
    ("/proc/[0-9]*", "/proc/[0-9]*"),
    ("/proc/uptime", "/proc/uptime"),
    ("/proc/sys/kernel/random/boot_id", "/proc/sys/kernel/random/boot_id"),
    ("/var/run/r7s_net_guard.pid", "/var/run/r7s_net_guard.pid"),
    # The "already started this boot" marker lives in /tmp (tmpfs on the
    # device, reset every boot). It MUST be sandboxed too: otherwise the
    # simulator would write to the *host* /tmp and leak state between runs.
    ("/tmp/r7s_mtp_started", "/tmp/r7s_mtp_started"),
    ("/user/", "/user/"),
]

STUB_HEAD = """#!/bin/sh
echo "$0 $*" >>"$SIMTRACE"
"""


def build_sandbox(sb, wrapper_text):
    """Materialise a fake device root and the rewritten wrapper."""
    for d in ("bin", "user", "opt/image", "opt/script", "proc", "var/run",
              "proc/sys/kernel/random", "tmp"):
        os.makedirs(os.path.join(sb, d), exist_ok=True)

    # /proc/uptime: a fixed, small value. The wrapper only logs it.
    with open(os.path.join(sb, "proc", "uptime"), "w") as fh:
        fh.write("6.58 20.24\n")

    # /proc/sys/kernel/random/boot_id: the fuse reads it to tell a new boot
    # from the same boot with the wrapper re-run.
    with open(os.path.join(sb, "proc", "sys", "kernel", "random", "boot_id"), "w") as fh:
        fh.write(SIM_BOOT_ID + "\n")

    # /opt/image/run_env: sourced by the degraded fallback. Sourcing it must
    # not be able to do anything, so it is empty on purpose.
    open(os.path.join(sb, "opt", "image", "run_env"), "w").close()

    stubs = {
        # telnetd is started inside an infinite loop; record once, do not loop.
        "telnetd": '#!/bin/sh\necho "EFFECT telnetd_start argv=[$*]" >>"$SIMTRACE"\n',
        "ins_wifi_mod": '#!/bin/sh\necho "EFFECT wifi_insmod" >>"$SIMTRACE"\n',
        "run_wpa_supplicant": '#!/bin/sh\necho "EFFECT supplicant_start" >>"$SIMTRACE"\n',
        "dhcp.sh": '#!/bin/sh\necho "EFFECT dhcp_start" >>"$SIMTRACE"\n',
        "get_epd_update_type": '#!/bin/sh\ntrue\n',
        # The MTP responder, started by the wrapper in life mode so that a
        # human keeps a file channel into /user. Record the intent only.
        "start_mtp_server": '#!/bin/sh\necho "EFFECT mtp_start" >>"$SIMTRACE"\n',
        "ifconfig": '#!/bin/sh\necho "          inet addr:127.0.0.1"\n',
        "date": '#!/bin/sh\necho "Mon Oct 19 19:00:00 CST 2026"\n',
        # factories: the vendor script never returns in reality; here it is a
        # marker that the handoff happened.
        "factory": '#!/bin/sh\necho "EFFECT exec_factory" >>"$SIMTRACE"\n',
        # setsid: detaches in reality. For the telnetd watchdog loop we only
        # want the intent, not an infinite loop; for everything else run it so
        # the real argument passing (guard mode) is exercised.
        "setsid": """#!/bin/sh
case "$*" in
  *telnetd*) echo "EFFECT telnetd_start argv=[$*]" >>"$SIMTRACE"; exit 0 ;;
esac
exec "$@"
""",
    }
    for name, body in stubs.items():
        p = os.path.join(sb, "bin", name)
        with open(p, "w") as fh:
            fh.write(body)
        os.chmod(p, 0o755)

    # guard stub: records the mode it was actually invoked with. This is what
    # proves the "$mode" quoting fix works, rather than assuming it does.
    guard = os.path.join(sb, "user", "r7s_net_guard.sh")
    with open(guard, "w") as fh:
        fh.write("""#!/bin/sh
echo "EFFECT guard_start argv=[$*]" >>"$SIMTRACE"
# The real guard takes a single-instance lock and records its pid there.
# The life-mode hand-back waits for that file before stopping the guard, so
# the stub must write it too -- otherwise the sandbox would exercise a
# different code path than the device does.
echo $$ > "$SIMSANDBOX/var/run/r7s_net_guard.pid"
exit ${SIM_GUARD_RC:-0}
""")
    os.chmod(guard, 0o755)

    probe = os.path.join(sb, "user", "r7s_coldboot_probe.sh")
    with open(probe, "w") as fh:
        fh.write('#!/bin/sh\necho "EFFECT coldboot_probe" >>"$SIMTRACE"\n')
    os.chmod(probe, 0o755)

    # Rewrite the wrapper's absolute paths into the sandbox.
    text = wrapper_text
    for real, fake in PATH_MAP:
        text = text.replace(real, sb + fake)
    # Time compression only: the degraded fallback sleeps 6s between the
    # supplicant and dhcp. Collapsing it keeps the ordering identical while
    # letting the trace finish inside the harness.
    text = text.replace("sleep 6", "sleep 0.2")
    # bare `date` in the log lines must resolve to the stub: PATH handles it.

    out = os.path.join(sb, "startqpe")
    with open(out, "w") as fh:
        fh.write(text)
    os.chmod(out, 0o755)
    return out


def run_scenario(name, wrapper_text, *, marker=False, guard=True,
                 koreader=True, guard_rc=0, chooser_ok=True, attempt=None,
                 chooser_blocks=False, last_reader=None, stray_ko=False,
                 backdoor_pass=False, telnet_off=False,
                 fuse=False, fuse_state=None, fuse_ok=None, fuse_env=None,
                 mtp_off=False, armed=False):
    """Execute the real script once and return (trace, exit_code, logs).

    ``chooser_blocks`` is the honest model of the KOReader path: picking
    KOReader does not make `koreader-launch.sh` return -- reader.lua carries on
    into the bookshelf -- so the wrapper stays parked on that line and never
    reaches anything below it. Modelling it as "returns promptly" is what makes
    a naive simulation report a clean run and hide the counter bug.
    """
    sb = tempfile.mkdtemp(prefix="r7sboot-")
    try:
        script = build_sandbox(sb, wrapper_text)

        # --- device state this scenario starts from
        if marker:
            open(os.path.join(sb, "user", "r7s_chooser_on"), "w").close()
        # The remembered reader is a separate file from the marker on purpose:
        # the marker is the switch ("does a chooser exist"), this is the value
        # ("which reader did I pick"). Writing it here is what lets the cases
        # below drive the two remembered paths instead of only the dialog one.
        if last_reader is not None:
            with open(os.path.join(sb, "user", "r7s_last_reader"), "w") as fh:
                fh.write(last_reader)
        if attempt is not None:
            with open(os.path.join(sb, "user", "chooser_attempt"), "w") as fh:
                fh.write(str(attempt))
        # r7s_ko_reboot_count present: lets us observe whether it is cleared
        with open(os.path.join(sb, "user", "r7s_ko_reboot_count"), "w") as fh:
            fh.write("2")

        # The two backdoor switches. Both are read by the wrapper **once, at
        # boot** -- which is exactly why they need a scenario of their own:
        # nothing that runs after the boot can change them, so a mistake here
        # is invisible until the next power cycle.
        if backdoor_pass:
            with open(os.path.join(sb, "user", "r7s_backdoor.pass"), "w") as fh:
                fh.write("simulated-pass\n")
        if telnet_off:
            open(os.path.join(sb, "user", "r7s_boot_telnet_off"), "w").close()

        # --- the cross-reboot link fuse (2026-12-09).
        #
        # The fuse is **off by default**: the switch file is what turns it on.
        # The state file carries the cross-boot memory, the ok file carries the
        # current boot's health facts (written by the guard on the device --
        # here we only seed it), and the env knobs shorten the timers so the
        # hand-back path can be exercised inside the harness.
        if fuse:
            open(os.path.join(sb, "user", "r7s_link_fuse_on"), "w").close()
        # The arming gate (2026-12-11): a fuse that is not armed must never
        # count a failure.  Otherwise a brand-new user who has not set up
        # WiFi yet ends up with a black screen -- life mode has no screen.
        # "Armed" = installed (the install itself runs over the factory's WiFi
        # transfer, so the WiFi is known good at that moment) or proven (the
        # guard reached ok once).
        if armed:
            open(os.path.join(sb, "user", "r7s_link_armed"), "w").close()
        if fuse_state is not None:
            with open(os.path.join(sb, "user", "r7s_link_fail.n"), "w") as fh:
                fh.write(fuse_state)
        if fuse_ok is not None:
            with open(os.path.join(sb, "user", "r7s_link_ok"), "w") as fh:
                fh.write(fuse_ok)
        # The USB file channel has its own kill switch (public users may
        # not want an MTP responder running all the time).
        if mtp_off:
            open(os.path.join(sb, "user", "r7s_mtp_off"), "w").close()

        # A stray reader.lua: a KOReader that was started outside the wrapper
        # (manually, over telnet) and outlived the handover. 2026-10-23 real
        # device: pid 11060, still holding /dev/input/event3 without grabbing
        # it, so the factory UI and KOReader both answered the same tap.
        stray_pid = None
        if stray_ko:
            stray_pid = 99999
            d = os.path.join(sb, "proc", str(stray_pid))
            os.makedirs(d, exist_ok=True)
            with open(os.path.join(d, "cmdline"), "w") as fh:
                fh.write("/user/koreader/luajit /user/koreader/reader.lua \0")

        if not guard:
            os.chmod(os.path.join(sb, "user", "r7s_net_guard.sh"), 0o644)

        kdir = os.path.join(sb, "user", "koreader")
        os.makedirs(kdir, exist_ok=True)
        if koreader:
            launch = os.path.join(kdir, "koreader-launch.sh")
            body = ('#!/bin/sh\n'
                    'echo "EFFECT chooser_run argv=[$*]" >>"$SIMTRACE"\n')
            if chooser_ok:
                body += 'touch "$SIMSANDBOX/user/r7s_chooser_ok"\n'
                if chooser_blocks:
                    # KOReader keeps running; the wrapper never returns.
                    body += 'sleep 30\n'
            with open(launch, "w") as fh:
                fh.write(body)
            os.chmod(launch, 0o755)

        trace = os.path.join(sb, "trace.log")
        env = dict(os.environ)
        env.update({
            "SIMTRACE": trace,
            "SIMSANDBOX": sb,
            "SIM_GUARD_RC": str(guard_rc),
            # stubs first; /bin/sh must still resolve to the real shell
            "PATH": os.path.join(sb, "bin") + ":/usr/bin:/bin",
        })
        for k, v in (fuse_env or {}).items():
            env[k] = str(v)

        import time
        proc = subprocess.Popen(["/bin/sh", script], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, env=env,
                                start_new_session=True)
        try:
            # ⛔ **这个超时是「判据」，不是「上限」**（2026-12-11 订正）：
            #   超时 ⇒ 进程**还活着** ⇒ 记成 blocked（KOReader 那条正常路径）。
            #   ⇒ 如果机器忙、脚本只是**晚了几秒**才正常退出，也会被这个超时
            #   误判成「还在驻留」⇒ 场景断言失败（2026-12-11 真出现过一次
            #   22/23，单独重跑又是 23/23 ⇒ **flaky 闸门**）。
            #   ⇒ 判据应该是「到点它**还**活着吗」，而不是「它**没**在 4 s 内退出」。
            #   ⇒ 给到 15 s：正常退出的场景无论多慢都会等到；只有真的驻留
            #      （沙箱里的 chooser 桩是 `sleep 30`）才会撞到这个上限。
            _, err = proc.communicate(timeout=15)
            blocked = False
            rc = proc.returncode
            stderr = (err or "").strip()
        except subprocess.TimeoutExpired:
            # Still parked inside koreader-launch.sh. That is the normal
            # KOReader path, not a failure -- record it as such.
            os.killpg(os.getpgid(proc.pid), 9)
            _, err = proc.communicate()
            blocked = True
            rc = None
            stderr = (err or "").strip()

        # Detached subshells (the degraded fallback) keep running after the
        # main shell execs the factory, so give them time to finish writing.
        # ⚠ **固定 sleep 是机器忙时的 flaky 来源**（同上）：子 shell 还没写完
        #   trace 我们就读了 ⇒ 少一条 EFFECT ⇒ 场景断言失败。
        #   ⇒ 保留 1.5 s 的下限（正常情况够），再加一段「等 trace 稳定」的轮询。
        time.sleep(1.5)
        settle_deadline = time.time() + 8.0
        last_size = -1
        while time.time() < settle_deadline:
            try:
                size = os.path.getsize(trace)
            except OSError:
                size = 0
            if size == last_size:
                break          # 连续两次读数相同 ⇒ 不再增长了
            last_size = size
            time.sleep(0.2)

        effects = []
        if os.path.exists(trace):
            for line in open(trace):
                line = line.strip()
                if line.startswith("EFFECT "):
                    effects.append(line[len("EFFECT "):])

        def read(p):
            fp = os.path.join(sb, "user", p)
            return open(fp).read() if os.path.exists(fp) else None

        blog = read("r7s_boot.log") or ""

        return {
            "scenario": name,
            "effects": effects,
            "blocked_in_chooser": blocked,
            "rc": rc,
            "stderr": stderr,
            "marker_after": os.path.exists(os.path.join(sb, "user", "r7s_chooser_on")),
            "chooser_attempt_after": read("chooser_attempt"),
            "ko_count_after": read("r7s_ko_reboot_count"),
            "stray_pid": stray_pid,
            "backdoor_disabled": telnet_off,
            "boot_log": blog,
            # fuse facts, derived from the real boot log / files
            "fuse_enabled": fuse,
            "fuse_armed": armed,
            "fuse_state_after": read("r7s_link_fail.n"),
            "fuse_ok_after": read("r7s_link_ok"),
            "life_mode": "life mode: link fuse tripped" in blog,
            "handoff": "handing the device back" in blog,
            "mtp_off": mtp_off,
        }
    finally:
        shutil.rmtree(sb, ignore_errors=True)


def check(r):
    """Safety invariants, evaluated on the real executed trace.

    I1-I5 must hold in every scenario: they are the ones whose violation costs
    the device. I6 is reported separately because a violation there is a
    latent-recovery bug, not an immediate brick.
    """
    e = r["effects"]
    res = []

    def idx(pred):
        for i, x in enumerate(e):
            if pred(x):
                return i
        return -1

    tel = idx(lambda x: x.startswith("telnetd_start"))
    net = [i for i, x in enumerate(e)
           if x.startswith(("guard_start", "guard_fallback", "wifi_insmod",
                            "supplicant_start", "dhcp_start"))
           or x.startswith("chooser_run")]

    if r.get("backdoor_disabled"):
        # The user asked for no backdoor: there is no telnet 2323 at all, so
        # "telnetd came first" has no meaning.  What must still hold is that
        # the wrapper *says so loudly* in the boot log -- otherwise the next
        # person to look at the device finds no channel and no explanation.
        res.append(("I1 telnetd before any network effect (n/a: backdoor disabled)",
                    True, "backdoor disabled by request"))
    else:
        res.append(("I1 telnetd before any network effect",
                    tel >= 0 and (not net or tel < min(net)),
                    f"telnetd@{tel} net@{net}"))

    has_wifi = any(x.startswith(("guard_start", "wifi_insmod")) for x in e)
    if r.get("handoff"):
        # The hand-back deliberately stops the guard before handing the device
        # to the factory: the guard holds a --no-qpe link that Qtopia would
        # tear down. From that point the factory's own WiFi service is the
        # network path -- that is the whole point of handing it back.
        res.append(("I2 a wifi path ran before handing over (n/a: hand-back stops the guard)",
                    True, "hand-back: the factory's own wifi service takes over"))
    else:
        res.append(("I2 a wifi path ran before handing over",
                    has_wifi, f"wifi_path={'yes' if has_wifi else 'NO'}"))

    fac = idx(lambda x: x.startswith("exec_factory"))
    # "exec is the last effect" is too strict: the degraded fallback deliberately
    # backgrounds the wifi bring-up, so supplicant/dhcp land after the handoff.
    # What must hold is that the handoff happens at all (unless we are parked in
    # the chooser on purpose) and that it never precedes the life channel.
    if r["blocked_in_chooser"]:
        res.append(("I3 factory handoff (n/a: parked in chooser)",
                    fac < 0, f"factory@{fac}"))
    elif r.get("life_mode") and not r.get("handoff"):
        # Life mode deliberately does NOT hand over to the factory: that is
        # the whole point (the factory's WiFi service would tear the guard's
        # link down). The hand-back is a separate, later path.
        res.append(("I3 factory handoff (n/a: life mode, still waiting)",
                    fac < 0, f"factory@{fac}"))
    else:
        res.append(("I3 factory handoff happens exactly once",
                    e.count("exec_factory") == 1, f"count={e.count('exec_factory')}"))
    if r.get("backdoor_disabled"):
        # Same exemption as I1: there is no telnetd to be "before".
        res.append(("I3b factory handoff after telnetd (n/a: backdoor disabled)",
                    True, "no telnetd by request"))
    else:
        res.append(("I3b factory handoff after telnetd",
                    fac < 0 or (tel >= 0 and tel < fac), f"factory@{fac} telnetd@{tel}"))

    ch = idx(lambda x: x.startswith("chooser_run"))
    res.append(("I4 chooser never runs before telnetd",
                ch < 0 or (tel >= 0 and tel < ch), f"chooser@{ch}"))

    bad = [x for x in e if "wlan_down" in x or "rmmod" in x]
    res.append(("I5 no irreversible wifi action", not bad, f"bad={bad}" or "clean"))

    # I7: a KOReader that was started outside the wrapper must not survive the
    # handover to the factory. It keeps /dev/input/event3 open and does not
    # grab it, so while it lives the factory UI and KOReader both answer the
    # same tap (2026-10-23 real device, pid 11060).
    #
    # Observable: the boot log, not the kill itself. `kill` is a **shell
    # builtin**, so a PATH stub for it is never consulted -- the simulator
    # cannot see the signal. The log line is the faithful witness, and the
    # "no stray -> no line" half of the assertion is what rules out a sweep
    # that fires on every boot.
    stray_lines = [ln for ln in r.get("boot_log", "").splitlines()
                   if "stray KOReader" in ln]
    if r.get("stray_pid"):
        pid = str(r["stray_pid"])
        res.append(("I7 stray KOReader killed before the factory handoff",
                    bool(stray_lines) and any(pid in ln for ln in stray_lines),
                    f"log={stray_lines}"))
    else:
        res.append(("I7 stray KOReader killed before the factory handoff (n/a)",
                    not stray_lines, f"log={stray_lines} or 'clean'"))

    # I8: the fuse's accounting write must happen **after** the guard is up.
    # /user is a dying card (one write ~1 s) and the link comes up only after
    # the guard starts, so a write placed before it would delay the link --
    # the one number this project refuses to let grow (AGENTS.md 0.0).
    if r.get("fuse_enabled"):
        lines = r.get("boot_log", "").splitlines()
        gi = next((i for i, ln in enumerate(lines) if "net guard started" in ln), -1)
        fi = next((i for i, ln in enumerate(lines) if "fuse: streak=" in ln), -1)
        # No accounting line at all is legitimate: the wrapper skips the write
        # when the state file already carries this boot's id (idempotent
        # re-run). What must never happen is a write *before* the guard.
        res.append(("I8 fuse accounting happens after the guard is up",
                    gi >= 0 and (fi < 0 or fi > gi), f"guard@{gi} fuse@{fi}"))

    # I9: when the device is handed back to the factory, the guard must be
    # stopped **first**. The guard runs --no-qpe in life mode; if it were
    # still holding the link when Qtopia came up, Qtopia would tear that
    # link down ("this link is not mine") and the telnet channel would die
    # -- the 2026-10-18 shape.
    if r.get("handoff"):
        lines = r.get("boot_log", "").splitlines()
        si = next((i for i, ln in enumerate(lines) if "guard stopped" in ln), -1)
        hi = next((i for i, ln in enumerate(lines) if "handing the device back" in ln), -1)
        res.append(("I9 hand-back stops the guard before the factory handoff",
                    si >= 0 and hi >= 0 and si < hi, f"stop@{si} handoff@{hi}"))

    # I10: the USB file channel must be up in **every** boot.
    #
    # This device has no second command channel (the USB kernel builds
    # mass_storage + MTP only -- no RNDIS/NCM/ACM/HID), so USB is worth
    # exactly one thing: a human being able to edit the files in /user,
    # which is where the whole boot chain lives. The vendor only starts the
    # MTP responder from inside Qtopia (udev -> notify -> the user confirms
    # in the factory UI -> start_upan), so on the KOReader path the
    # responder is simply not there -- measured on the real device:
    # `pidof mtp-server` = none.
    mtp = [x for x in e if x.startswith("mtp_start")]
    if r.get("mtp_off"):
        res.append(("I10 USB file channel started (n/a: switched off by /user/r7s_mtp_off)",
                    not mtp, f"mtp_start x{len(mtp)}"))
    else:
        res.append(("I10 USB file channel (MTP responder) started at boot",
                    len(mtp) == 1, f"mtp_start x{len(mtp)}"))

    return res


def check_dispatch(r, want):
    """Assert the remembered-choice dispatch on the real trace.

    The safety invariants in check() only say "whatever we did, we did it
    safely". They cannot say "we did the right thing", because a wrapper that
    ignored r7s_last_reader entirely would still pass all of them. These
    assertions are the other half: for a given remembered value, which branch
    must run -- and in particular, --r7s-chooser must only be passed when a
    dialog is actually meant to appear.
    """
    e = r["effects"]
    calls = [x for x in e if x.startswith("chooser_run")]
    guards = [x for x in e if x.startswith("guard_start")]
    res = []

    if "dialog" in want:
        # --r7s-chooser is the flag that makes the lua side show the box.
        shown = any("--r7s-chooser" in x for x in calls)
        res.append((f"D1 dialog shown = {want['dialog']}",
                    shown == want["dialog"], f"calls={calls}"))

    if "guard" in want:
        mode = guards[0].split("argv=")[-1] if guards else "(no guard)"
        res.append((f"D2 guard mode = {want['guard']}",
                    want["guard"] in mode, f"mode={mode}"))

    if "parked" in want:
        res.append((f"D3 parked in KOReader = {want['parked']}",
                    r["blocked_in_chooser"] == want["parked"],
                    f"blocked={r['blocked_in_chooser']}"))

    if "telnet_login" in want:
        # Which login program the backdoor telnetd was started with.
        # "r7s_login.sh" means password mode; "/bin/sh" means no password.
        tels = [x for x in e if x.startswith("telnetd_start")]
        argv = tels[0] if tels else "(no telnetd)"
        want_login = want["telnet_login"]
        if want_login is None:
            # The backdoor must be off entirely.
            res.append(("D4 backdoor telnetd not started at all",
                        not tels, f"tels={tels}"))
            logged = "DISABLED" in r.get("boot_log", "")
            res.append(("D5 boot log says the backdoor is disabled",
                        logged,
                        "found" if logged else "boot log does not mention it"))
        else:
            res.append((f"D4 backdoor login program = {want_login}",
                        want_login in argv, f"argv={argv}"))

    # --- the cross-reboot link fuse (2026-12-09) ---------------------------
    if "fuse_inert" in want:
        # The switch file is the only thing that turns the fuse on. Without it
        # the wrapper must not touch a single fuse state file and must not
        # enter life mode -- "off" has to mean off, byte for byte.
        # (The MTP responder is a *separate* always-on feature -- it is the
        # USB file channel, not part of the fuse.)
        touched = (r.get("fuse_state_after") or r.get("fuse_ok_after")
                   or r.get("life_mode"))
        res.append(("D6 fuse is completely inert without the switch file",
                    (not touched) == want["fuse_inert"],
                    f"state={r.get('fuse_state_after')!r} ok={r.get('fuse_ok_after')!r} "
                    f"life={r.get('life_mode')}"))

    if "life_mode" in want:
        res.append((f"D7 life mode entered = {want['life_mode']}",
                    bool(r.get("life_mode")) == want["life_mode"],
                    f"life={r.get('life_mode')}"))

    if "mtp" in want:
        got = any(x.startswith("mtp_start") for x in e)
        res.append((f"D8 MTP responder started = {want['mtp']}",
                    got == want["mtp"], f"mtp={got}"))

    if "no_factory" in want:
        got = "exec_factory" not in e
        res.append((f"D9 no factory handoff = {want['no_factory']}",
                    got == want["no_factory"], f"effects={e}"))

    if "handoff" in want:
        got = bool(r.get("handoff"))
        res.append((f"D10 device handed back to the factory = {want['handoff']}",
                    got == want["handoff"], f"handoff={got}"))

    if "fuse_state_streak" in want:
        raw = (r.get("fuse_state_after") or "").strip()
        first = raw.split()[0] if raw else "(none)"
        res.append((f"D11 fuse streak after this boot = {want['fuse_state_streak']}",
                    first == str(want["fuse_state_streak"]),
                    f"streak={first!r} raw={raw!r}"))
    return res


def counter_finding(r):
    """Is the KO crash fuse left latched by this path?

    ko-watch.sh only ever increments /user/r7s_ko_reboot_count. Three things
    can clear it, and which one applies depends on where the boot ended up:

      * the wrapper's step 4, on every path that reaches it (factory, timeout,
        chooser-crashed);
      * r7s-chooser.lua's mark_ok(), when the dialog confirmed a real pick;
      * koreader-launch.sh's grace timer, KO_WATCH_GRACE (180 s) after launch.

    That third one is why "counter is still 2" is not by itself a bug: while
    KOReader is running, the counter is *meant* to stay put, and only gets
    forgiven once the app has survived the grace period. Clearing it at launch
    instead would forgive a boot that dies immediately, every boot, forever --
    the fuse would never latch. So an unchanged counter while parked in
    KOReader is the design, not a finding.
    """
    cleared = (r["ko_count_after"] or "").strip() == "0"
    if cleared:
        return "ok", "counter cleared to 0"
    if r.get("life_mode"):
        # Life mode never reaches the wrapper's step 4 (it leaves the normal
        # path entirely), so the counter is not cleared here. It does not
        # matter: KOReader is not running in life mode, and the next boot on
        # the normal path clears it.
        return "ok", ("life mode leaves before step 4 (no KOReader in life mode) "
                      "-> the counter is cleared on the next normal boot")
    if r["blocked_in_chooser"]:
        return "ok", ("KOReader is running -> the launcher's grace timer "
                      "owns the clear")
    took_koreader = any(x.startswith("chooser_run") for x in r["effects"])
    if took_koreader:
        return "WARN", ("counter still 2 after koreader-launch.sh returned -> "
                        "no clearer ran on this path")
    return "FAIL", "counter not cleared on a path that does reach the clear"


SCENARIOS = [
    # name, kwargs, expected dispatch (None = safety invariants only)
    ("A factory path (no marker) -- P2 baseline",
     dict(marker=False), None),
    ("B marker on, no remembered choice -> dialog, KOReader picked (does not return)",
     dict(marker=True, chooser_ok=True, chooser_blocks=True),
     dict(dialog=True, guard="--expect-qpe", parked=True)),
    ("C marker on, chooser returns without ok (factory picked / timeout)",
     dict(marker=True, chooser_ok=False, attempt=0), None),
    ("D same, on the 3rd attempt -> fuse removes the marker",
     dict(marker=True, chooser_ok=False, attempt=2), None),
    ("E marker on but koreader-launch missing -> chooser skipped",
     dict(marker=True, koreader=False), None),
    ("F guard missing/not executable -> degraded fallback",
     dict(marker=False, guard=False), None),
    # --- the remembered-choice paths (2026-10-21). Two things can go wrong
    # here and both are silent: remembering "koreader" but still showing the
    # dialog (so the feature does nothing), and remembering "koreader" while
    # leaving the guard at --expect-qpe (it then waits ~5 min for a Qtopia that
    # this boot will never start, so there is no network, so no telnet).
    ("G remembered koreader -> no dialog, straight to KOReader, guard may take over at once",
     dict(marker=True, last_reader="koreader", chooser_blocks=True),
     dict(dialog=False, guard="--no-qpe", parked=True)),
    ("H remembered factory -> no dialog, straight to the factory",
     dict(marker=True, last_reader="factory"),
     dict(dialog=False, guard="--expect-qpe", parked=False)),
    # A typo or a truncated write must degrade to "ask", never to a guess:
    # guessing would silently lock the device into the wrong reader with no
    # on-screen way back.
    ("I junk in last_reader -> must ask, not guess",
     dict(marker=True, last_reader="koreder", chooser_ok=False, attempt=0),
     dict(dialog=True, guard="--expect-qpe", parked=False)),
    # A KOReader started outside the wrapper (manually, over telnet) must not
    # survive the handover: it would keep reading the touch node and answer
    # taps that were meant for the factory UI.
    ("J stray KOReader alive at handover -> must be killed before the factory",
     dict(marker=True, last_reader="factory", stray_ko=True), None),
    # --- the two backdoor switches (2026-12-06).
    #
    # Both are read by the wrapper ONCE, at boot.  Nothing that runs later
    # can change them, so a mistake is invisible until the next power cycle --
    # which is why they are worth a scenario each instead of a code reading.
    ("K no pass file -> backdoor runs with no password (/bin/sh)",
     dict(marker=False), dict(telnet_login="/bin/sh")),
    ("L pass file present -> backdoor switches to the password login program",
     dict(marker=False, backdoor_pass=True), dict(telnet_login="r7s_login.sh")),
    ("M telnet_off present -> no backdoor at all, and the boot log says so",
     dict(marker=False, telnet_off=True), dict(telnet_login=None)),
    # --- the cross-reboot link fuse (2026-12-09).
    #
    # The fuse is OFF unless /user/r7s_link_fuse_on exists. These scenarios
    # are the whole point of the feature: "off" must be inert, the counter
    # must be idempotent and fail-safe, and a tripped fuse must never trap
    # the device (the hand-back path must exist).
    ("N fuse switch absent -> the feature is completely inert",
     dict(marker=False), dict(fuse_inert=True)),
    ("O fuse on, no history -> streak 0, normal path, state recorded",
     dict(marker=False, fuse=True, armed=True), dict(fuse_state_streak="0")),
    ("P fuse on, one failed boot before -> life mode (guard --no-qpe, MTP up, no factory)",
     dict(marker=False, fuse=True, armed=True, fuse_state="1 old-boot-id"),
     dict(life_mode=True, guard="--no-qpe", mtp=True, no_factory=True)),
    ("Q fuse on, previous boot DID build the link -> streak reset, normal path",
     dict(marker=False, fuse=True, armed=True, fuse_state="1 old-boot-id",
          fuse_ok="old-boot-id 1 1 20"),
     dict(fuse_state_streak="0")),
    ("R fuse on, state file carries THIS boot's id -> idempotent, no double count",
     dict(marker=False, fuse=True, armed=True, fuse_state=f"1 {SIM_BOOT_ID}"),
     dict(fuse_state_streak="1")),
    ("S fuse on, corrupt state file -> treated as 0 and rewritten in standard form",
     dict(marker=False, fuse=True, armed=True, fuse_state="garbage"),
     dict(fuse_state_streak="0")),
    ("T life mode + no-link timeout 0 -> hand the device back to the factory",
     dict(marker=False, fuse=True, armed=True, fuse_state="1 old-boot-id",
          fuse_env={"R7S_FUSE_LIFE_NO_NET": "0"}),
     dict(life_mode=True, guard="--no-qpe", mtp=True, handoff=True)),
    # --- the USB file channel (2026-12-10).
    #
    # It is the only way a human can change /user, and /user is where the
    # whole boot chain lives. It must therefore be up in every boot, and it
    # must be possible to switch it off for users who do not want it.
    ("U USB file channel switched off (/user/r7s_mtp_off) -> no responder",
     dict(marker=False, mtp_off=True), dict(mtp=False)),
    # --- the arming gate (2026-12-11).
    #
    # The fuse counts "boots that never built a link".  For a brand-new user
    # the most common reason for that is "I have not set up WiFi yet" -- and
    # life mode has **no screen**.  So the fuse may only count failures on a
    # device that is **armed**: installed (the install runs over the factory's
    # WiFi transfer, so the WiFi is known good at that moment) or proven (the
    # guard reached ok once).  Unarmed => the counter is reset to zero and the
    # fuse can never trip -- and the stale count from before the arming must
    # not survive either, or arming would trip it on the spot.
    ("W fuse on but NOT armed -> the counter is reset to 0 and it cannot trip",
     dict(marker=False, fuse=True, fuse_state="1 old-boot-id"),
     dict(life_mode=False, fuse_state_streak="0", guard="--expect-qpe")),
    # The same thing with the fuse switched off entirely: not even the arming
    # bookkeeping happens -- a state file that is already on the device is left
    # exactly as it is (no rewrite to "0", no counting, no life mode).
    ("X fuse off -> not even the arming bookkeeping happens",
     dict(marker=False, fuse_state="1 old-boot-id"),
     dict(fuse_state_streak="1")),
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--script", default=DEFAULT_WRAPPER)
    ap.add_argument("--trace", help="print the full trace for one scenario letter")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    wrapper_text = open(args.script).read()

    runs = [(n, run_scenario(n, wrapper_text, **kw), want)
            for n, kw, want in SCENARIOS]

    if args.trace:
        for n, r, _want in runs:
            if n.startswith(args.trace):
                print(f"=== {n} ===")
                for i, x in enumerate(r["effects"], 1):
                    print(f"  {i:2d}. {x}")
                print(f"  rc={r['rc']}  marker_after={r['marker_after']}  "
                      f"attempt={r['chooser_attempt_after']!r}  "
                      f"ko_count={r['ko_count_after']!r}")
                return 0
        print(f"no scenario starts with {args.trace!r}", file=sys.stderr)
        return 2

    failed = 0
    payload = []
    for n, r, want in runs:
        checks = check(r)
        # Dispatch assertions are graded too: a wrapper that ignored
        # r7s_last_reader would pass every safety invariant and still be wrong.
        if want:
            checks = checks + check_dispatch(r, want)
        bad = [c for c in checks if not c[1]]
        if bad:
            failed += 1
        payload.append({**r, "checks": [
            {"invariant": i, "ok": ok, "detail": d} for i, ok, d in checks]})

        if not args.json:
            print(f"\n=== {n} ===")
            for i, x in enumerate(r["effects"], 1):
                print(f"  {i:2d}. {x}")
            if r["blocked_in_chooser"]:
                print("       ... wrapper is still parked inside "
                      "koreader-launch.sh (KOReader never returns)")
            for inv, ok, d in checks:
                print(f"       {'ok  ' if ok else 'FAIL'} {inv}  [{d}]")
            sev, why = counter_finding(r)
            if sev != "ok":
                print(f"       {sev} I6 ko crash counter  [{why}]")
            if r["stderr"]:
                print(f"       stderr: {r['stderr']}")

    if args.json:
        print(json.dumps(payload, indent=2))
    else:
        print(f"\n{len(runs) - failed}/{len(runs)} scenarios pass all invariants")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
