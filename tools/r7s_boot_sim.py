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

# Every absolute path the wrapper touches, mapped into the sandbox. Order
# matters: longer prefixes first so /opt/script/x does not get eaten by /opt.
PATH_MAP = [
    ("/usr/bin/setsid", "/bin/setsid"),
    ("/sbin/telnetd", "/bin/telnetd"),
    ("/opt/script/startqpe_guowen_v6", "/bin/factory"),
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
    ("/user/", "/user/"),
]

STUB_HEAD = """#!/bin/sh
echo "$0 $*" >>"$SIMTRACE"
"""


def build_sandbox(sb, wrapper_text):
    """Materialise a fake device root and the rewritten wrapper."""
    for d in ("bin", "user", "opt/image", "opt/script", "proc"):
        os.makedirs(os.path.join(sb, d), exist_ok=True)

    # /proc/uptime: a fixed, small value. The wrapper only logs it.
    with open(os.path.join(sb, "proc", "uptime"), "w") as fh:
        fh.write("6.58 20.24\n")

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
                 backdoor_pass=False, telnet_off=False):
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

        import time
        proc = subprocess.Popen(["/bin/sh", script], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, env=env,
                                start_new_session=True)
        try:
            _, err = proc.communicate(timeout=4)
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
        time.sleep(1.5)

        effects = []
        if os.path.exists(trace):
            for line in open(trace):
                line = line.strip()
                if line.startswith("EFFECT "):
                    effects.append(line[len("EFFECT "):])

        def read(p):
            fp = os.path.join(sb, "user", p)
            return open(fp).read() if os.path.exists(fp) else None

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
            "boot_log": read("r7s_boot.log") or "",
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
