#!/usr/bin/env python3
"""Baseline drift checker for the R7s project.

Why this exists
---------------
Three external code lines decide what the device actually does:

    1. KOReader upstream   (koreader/koreader)     -- the runtime
    2. WeRead plugin upstream (finlater/weread.koplugin) -- the plugin
    3. Our fork of it      (wuruofan/weread.koplugin)   -- where our changes live

Until now their pins lived as hardcoded constants in shell scripts
(``make-dist.sh``, ``weread-fetch.sh``, ``weread-install.sh``) and nobody could
answer, in one command:

    * has upstream moved on?          -> "we are behind, on a version we did not test"
    * is the device running *our* pin? -> "the box drifted, or something updated itself"
    * do our edits to upstream files still hold against the new upstream?

This tool answers all three, reading the machine-readable registry
``build/r7s/baselines.tsv``.

What it does NOT do
-------------------
* It never writes to the device.
* It never reboots.
* It never touches the radio (AGENTS.md 0.1: wlan0 is the only life channel).

Usage
-----
    python3 tools/r7s_baseline_check.py                # upstream drift only (no device)
    python3 tools/r7s_baseline_check.py --device       # also verify the device against the pins
    python3 tools/r7s_baseline_check.py --koreader     # one line only
    python3 tools/r7s_baseline_check.py --weread
    python3 tools/r7s_baseline_check.py --json         # machine readable

Exit codes
----------
    0  everything matches the registry
    1  drift found (device mismatch, or an upstream release we have not pinned)
    2  the checker itself could not run (no network, no registry, ...)

Notes on the device probe
-------------------------
The device check is read-only: it reads ``/user/koreader/git-rev`` and the
plugin's ``_meta.lua``.  Both are plain file reads, so it is safe to run at any
time -- but note the telnet channel is the *only* command channel this device
has (AGENTS.md 0.1), so the tool treats it as precious: one connection, one
script, no loops.
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASELINES = os.path.join(ROOT, "build", "r7s", "baselines.tsv")
SNAPSHOT_DIR = os.path.join(ROOT, "artifacts", "upstream-baseline")
PORT_DIR = os.path.join(ROOT, "build", "r7s", "koreader-port")

# The upstream files we replace wholesale, and the repo file that replaces them.
# The snapshot dir holds the pristine upstream copy of each, so a new upstream
# release can be diffed against it without unpacking the whole zip.
OVERLAID_UPSTREAM_FILES = [
    {
        "upstream": "ffi/framebuffer_sunxi.lua",
        "ours": "build/r7s/koreader-port/fb_sunxi.device.lua",
        "snapshot": "koreader-v2026.07.1/ffi/framebuffer_sunxi.lua",
    },
    {
        "upstream": "frontend/device.lua",
        "ours": "build/r7s/koreader-port/frontend-device.lua",
        "snapshot": "koreader-v2026.07.1/frontend/device.lua",
    },
]


# ----------------------------------------------------------------- registry

def read_registry():
    """Parse build/r7s/baselines.tsv into a list of dicts.

    The file is tab-separated with a leading comment block (lines starting
    with '#') and a header row.  Blank lines are ignored.
    """
    if not os.path.exists(BASELINES):
        return None
    rows = []
    header = None
    with open(BASELINES, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            fields = line.split("\t")
            if header is None:
                header = [f.strip() for f in fields]
                continue
            row = {}
            for key, val in zip(header, fields):
                row[key] = val.strip()
            rows.append(row)
    return rows


# ------------------------------------------------------------------- github

# The `gh` CLI is not always on PATH: agent runtimes and non-login shells
# often carry a trimmed PATH that omits /usr/local/bin, where Homebrew puts
# it.  Looking it up once, with the usual install locations as a fallback,
# keeps the tool working regardless of how it was invoked -- and lets us say
# "gh not found" instead of the misleading "could not reach GitHub".
GH_CANDIDATES = [
    "gh",
    "/opt/homebrew/bin/gh",
    "/usr/local/bin/gh",
    "/usr/bin/gh",
    os.path.expanduser("~/.local/bin/gh"),
]


def find_gh():
    """Absolute path to the `gh` CLI, or None."""
    for cand in GH_CANDIDATES:
        if os.path.isabs(cand):
            if os.path.exists(cand) and os.access(cand, os.X_OK):
                return cand
        else:
            found = shutil.which(cand)
            if found:
                return found
    return None


def gh_json(args):
    """Run `gh api` and return parsed JSON.

    Returns one of:
      ("ok", data)      -- parsed JSON
      ("no-cli", None)  -- the gh CLI could not be found
      ("error", None)   -- gh ran but failed (network, auth, 404, ...)

    The three cases are kept apart because they mean very different things
    to the reader: "gh is missing" is a local setup problem, while "error"
    is a question for the network.
    """
    gh = find_gh()
    if not gh:
        return ("no-cli", None)
    try:
        proc = subprocess.run(
            [gh, "api"] + args,
            capture_output=True, text=True, timeout=60,
        )
    except (OSError, subprocess.TimeoutExpired):
        return ("error", None)
    if proc.returncode != 0:
        return ("error", None)
    try:
        return ("ok", json.loads(proc.stdout))
    except ValueError:
        return ("error", None)


def gh_json_or_none(args):
    """`gh_json` for the simple cases; None when it failed for any reason."""
    status, data = gh_json(args)
    return data if status == "ok" else None


def upstream_latest_release(repo):
    """Latest *stable* release of a GitHub repo: (tag, published_at) or None.

    Prereleases are skipped on purpose: KOReader publishes an `ota` prerelease
    channel that is not something we would ever pin a device to.

    Returns the tuple, or one of the strings "no-releases" / "unreachable" /
    "no-cli" so the caller can tell "this repo has none" from "we could not
    ask" from "the gh CLI is missing" -- they mean very different things
    (a fork carries no release assets; a missing CLI is a local setup
    problem, not a network one).
    """
    status, releases = gh_json([f"repos/{repo}/releases?per_page=30"])
    if status == "no-cli":
        return "no-cli"
    if status != "ok":
        return "unreachable"
    if not releases:
        return "no-releases"
    for rel in releases:
        if rel.get("draft") or rel.get("prerelease"):
            continue
        return (rel.get("tag_name"), rel.get("published_at"))
    return "no-releases"


def upstream_tags(repo, limit=10):
    """Newest tags by creation order (tag names are not sortable in general)."""
    data = gh_json_or_none([f"repos/{repo}/tags?per_page={limit}"])
    if not data:
        return []
    return [t.get("name") for t in data if t.get("name")]


def asset_digest(repo, tag, asset_name):
    """The sha256 GitHub publishes for a release asset, or None."""
    rel = gh_json_or_none([f"repos/{repo}/releases/tags/{tag}"])
    if not rel:
        return None
    for asset in rel.get("assets") or []:
        if asset.get("name") == asset_name:
            digest = asset.get("digest") or ""
            if digest.startswith("sha256:"):
                return digest.split(":", 1)[1]
            return None
    return None


# ------------------------------------------------------------------- device

# The device probe is deliberately built around two hard-won facts about this
# channel (both verified on the real device on 2026-12-05):
#
#  1. The shell **echoes every command** before running it.  So a marker that
#     is printed by `echo MARKER` appears twice: once inside the echoed
#     command line, once as real output.  Matching "the first MARKER" picks
#     the echo and yields the wrong line.
#  2. A **single command line longer than ~1000 characters is cut off
#     silently** (busybox ash line buffer).  A long path plus a long pipeline
#     gets folded, and the result line ends up glued to a fragment of the
#     command.
#
# The probe therefore does two things:
#   * wraps each value in its own prefix (`K=`, `V=`, `D=`) **inside the
#     command substitution**, so the echoed command text contains `$(...)`
#     rather than the value -- the prefix therefore only matches real output;
#   * keeps every command short, changing directory once instead of repeating
#     the long plugin path.
#
# The prefix is then matched with the **last** occurrence, because the echo
# comes first and the real output after it.
DEVICE_PROBE_SCRIPT = r"""
echo "K=$(cat /user/koreader/git-rev)"
cd /user/koreader/plugins/weread.koplugin
echo "V=$(grep version _meta.lua | head -1)"
echo "D=$(ls -d /user/koreader/plugins/weread.koplugin)"
echo "W=$(md5sum /opt/script/startqpe 2>/dev/null | cut -d' ' -f1)"
echo "U=$(md5sum /user/r7s_startqpe.sh 2>/dev/null | cut -d' ' -f1)"
echo "__END__"
"""


def device_version_probe():
    """Ask the device for its KOReader version and plugin version.

    Read-only, one connection, one script.  Returns a dict; empty values mean
    "could not determine" (device offline, or the file is not there).
    """
    sys.path.insert(0, os.path.join(ROOT, "tools"))
    try:
        import r7s_verify as v
    except ImportError:
        return {"_error": "r7s_verify.py could not be imported"}

    try:
        out = v.send_raw(DEVICE_PROBE_SCRIPT, settle=6.0, timeout=30.0)
    except Exception as exc:            # noqa: BLE001 - never crash the checker
        return {"_error": str(exc)}

    def last_value(prefix):
        """The value of the last `<prefix>...` line in the output.

        The echoed command line also contains the prefix, but only as part of
        `echo "PREFIX=$(...)"` -- so we require the prefix to be followed by
        the value directly (no quote, no `$`).
        """
        best = ""
        for m in re.finditer(re.escape(prefix) + r"([^\r\n]*)", out):
            value = m.group(1)
            # Skip the echoed command: it continues with `"` or `$(`.
            if value.startswith(('"', "$")) or value.startswith(" "):
                # A value may legitimately start with a space (grep keeps the
                # indentation of the source line), so only reject the two
                # echo shapes above.
                if value.startswith(('"', "$")):
                    continue
            best = value
        return best.strip()

    gorev = last_value("K=")
    plugin = last_value("V=")
    plugin_dir = last_value("D=")
    wrapper_md5 = last_value("W=")
    user_wrapper_md5 = last_value("U=")

    def clean_version(value):
        """Pull `1.2.3` out of a `version = "1.2.3",` line."""
        if not value:
            return ""
        m = re.search(r'version\s*=\s*"([^"]+)"', value)
        return m.group(1) if m else ""

    return {
        "koreader": gorev,
        "plugin_version": clean_version(plugin),
        "plugin_installed": bool(plugin_dir) and plugin_dir not in ("", "__MISSING__"),
        "wrapper_md5": wrapper_md5,
        "user_wrapper_md5": user_wrapper_md5,
    }


# ------------------------------------------------------------------ overlay

# Scripts that run **on the device** (busybox ash).  Two rules apply to them,
# both learned from running the real thing on 2026-12-05:
#
#   * their printed output stays ASCII-only.  The device itself keeps UTF-8
#     fine (measured: `echo "中文ABC" > /tmp/x` gave a 10-byte file and `cat`
#     showed the Chinese intact) -- but ASCII is the house convention, so
#     every read-back path (telnet, `od -c`, `grep`, hexdump) stays
#     unambiguous and a lossy reader can never hide a log line;
#   * they must not use `dirname --` -- busybox 1.18.3's dirname rejects the
#     double dash, prints its usage and returns an error.
#
# Comments may be in any language; only the *printed* strings matter.
DEVICE_SIDE_SCRIPTS = [
    "build/r7s/koreader-port/weread-install.sh",
    "build/r7s/r7s_net_guard.sh",
    "build/r7s/r7s_guard_watchdog.sh",
    "build/r7s/r7s_net_rollback.sh",
    "build/r7s/koreader-launch.sh",
    "build/r7s/startqpe-wrapper.sh",
    "build/r7s/startqpe-shim.sh",
]

# Pre-existing violations that are known and deliberately not fixed yet.
#
# Empty as of 2026-12-05: the 16 Chinese error messages in koreader-launch.sh
# were translated to English, so the device now prints them intact.  The list
# is kept (rather than deleted) because it is the mechanism for tracking a
# violation we know about but do not want to fix right now -- e.g. one on the
# boot chain, where a change needs a reboot to take effect.
#
# Format: (script path, line number) -- the line number pins the exact spot,
# so an unrelated edit that shifts the file still gets reported.
KNOWN_DEVICE_SIDE_ISSUES = [
]


def strip_shell_comment(line):
    """Remove a trailing `#` comment, respecting quotes.

    The device scripts carry a lot of Chinese **in comments**, including
    trailing ones (`VAR=0   # 说明`).  Those are never printed, so they must
    not be reported.  A `#` inside a quoted string is not a comment either.
    """
    out = []
    in_single = in_double = False
    i = 0
    while i < len(line):
        ch = line[i]
        if ch == "\\" and i + 1 < len(line):
            out.append(line[i:i + 2])
            i += 2
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == "#" and not in_single and not in_double:
            break
        out.append(ch)
        i += 1
    return "".join(out)


def device_side_rules():
    """Check the two device-shell rules against every device-side script.

    Returns (problems, known): two lists of human-readable strings.  The
    first holds violations that are new or unlisted; the second holds the
    pre-existing ones we decided to track rather than fix right now.
    """
    problems = []
    known = []
    for rel in DEVICE_SIDE_SCRIPTS:
        path = os.path.join(ROOT, rel)
        if not os.path.exists(path):
            continue
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                lines = fh.read().splitlines()
        except OSError:
            continue

        for num, line in enumerate(lines, 1):
            code = strip_shell_comment(line)
            if not code.strip():
                continue                      # a comment-only line prints nothing
            # Non-ASCII on a printed line is a house-style violation.  The
            # device would print it correctly (measured 2026-12-05), but ASCII
            # keeps every read-back path unambiguous.
            if any(ord(ch) > 126 for ch in code):
                message = (
                    f"{rel}:{num}: non-ASCII in a printed line -- device-side "
                    f"log lines stay ASCII by convention"
                )
                if (rel, num) in KNOWN_DEVICE_SIDE_ISSUES:
                    known.append(message)
                else:
                    problems.append(message)
            if "dirname --" in code:
                problems.append(
                    f"{rel}:{num}: uses `dirname --` -- busybox 1.18.3 rejects "
                    f"the double dash (use the bare form)"
                )
    return problems, known


# Which scripts are expected to carry a hardcoded **fallback** copy of the pin,
# and which are expected to read it from the registry.  A script in the second
# group that grows a hardcoded version is a regression: two copies of one fact
# is exactly what the registry was introduced to stop.
FALLBACK_SCRIPTS = {
    "build/r7s/make-dist.sh": "koreader",
    "build/r7s/koreader-port/weread-install.sh": "weread-upstream",
}
REGISTRY_READING_SCRIPTS = [
    "build/r7s/koreader-port/weread-fetch.sh",
    "build/r7s/koreader-port/apply.sh",
]


def script_constants():
    """The version/digest constants hardcoded in the install scripts.

    These are a **second copy** of the pins: the registry says one thing, the
    scripts that actually fetch and install say another.  That divergence is
    exactly the kind of drift this tool exists to catch, so it is checked
    rather than left to memory.
    """
    found = []
    for rel in list(FALLBACK_SCRIPTS) + REGISTRY_READING_SCRIPTS:
        path = os.path.join(ROOT, rel)
        if not os.path.exists(path):
            continue
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError:
            continue
        # A **hardcoded** constant is an assignment of a literal:
        #     VER="1.6.0"
        #     KO_VERSION="${KO_VERSION:-2026.07.1}"   (a shell default)
        # A line that only *references* the variable (`VER="${VER#v}"`,
        # `VER=$VER`) is not a second copy of the fact, so it must not be
        # picked up here -- hence the "starts with $" filter.
        raw_vers = re.findall(
            r'^(?:VER|KO_VERSION)=(?:"([^"\n]*)"|([^\s"\n]+))\s*$', text, re.M)
        vers = []
        for a, b in raw_vers:
            value = a if a != "" else b
            if value.startswith("$"):
                continue
            vers.append(normalise_version(value))
        shas = re.findall(r'^(?:SHA256|SHA256_EXPECTED)="?([0-9a-f]{64})"?', text, re.M)
        found.append({
            "script": rel,
            "versions": [normalise_version(v) for v in vers],
            "sha256": shas,
        })
    return found


def normalise_version(value):
    """Reduce a version string to a comparable form.

    Two wrinkles show up in the scripts:
      * a leading "v"  -- the registry writes v2026.07.1, the scripts 2026.07.1
      * a shell default -- `${KO_VERSION:-2026.07.1}` means "2026.07.1 unless
        overridden", so the default is the real value.
    """
    value = value.strip()
    m = re.search(r'\$\{[A-Z_]+:-([^}]+)\}', value)
    if m:
        value = m.group(1).strip()
    value = value.strip('"\'')
    if value.startswith("v"):
        value = value[1:]
    return value


def registry_version(value):
    """Same normalisation, applied to the registry side."""
    return (value or "").strip().lstrip("v")


def constants_vs_registry(rows):
    """Compare the scripts' hardcoded constants against the registry.

    Two kinds of check:

    * A script in FALLBACK_SCRIPTS carries a copy of the pin for the case
      where the registry cannot be read (the device cannot read the repo).
      That copy **must** equal the registry, or the device would install a
      different version than the registry claims.

    * A script in REGISTRY_READING_SCRIPTS must NOT carry a hardcoded
      version at all -- it is supposed to read the registry.  A version
      creeping back in means two sources of truth again.
    """
    issues = []

    by_name = {r.get("线名"): r for r in rows}

    for entry in script_constants():
        rel = entry["script"]

        if rel in REGISTRY_READING_SCRIPTS:
            for ver in entry["versions"]:
                issues.append(
                    f"{rel}: hardcodes a version ({ver}) -- it should read "
                    f"the registry (build/r7s/baselines.tsv) instead"
                )
            for sha in entry["sha256"]:
                issues.append(
                    f"{rel}: hardcodes a sha256 -- it should read the registry"
                )
            continue

        line_name = FALLBACK_SCRIPTS.get(rel)
        row = by_name.get(line_name)
        if not row:
            continue

        want_ver = registry_version(row.get("基线标识", ""))
        for ver in entry["versions"]:
            if want_ver and ver != want_ver:
                issues.append(
                    f"{rel}: fallback pin is {ver} but the registry pins {want_ver}"
                )

        want_sha = row.get("制品SHA256", "")
        for sha in entry["sha256"]:
            if want_sha and sha != want_sha:
                issues.append(
                    f"{rel}: fallback sha256 does not match the registry"
                )

    return issues


def overlay_status():
    """How far our wholesale replacements have drifted from the archived base.

    For each overlaid upstream file: diff our version against the archived
    upstream snapshot and report the size of the difference.  A number that
    grows over time means the overlay is accumulating; it does not by itself
    mean anything is broken.
    """
    results = []
    for entry in OVERLAID_UPSTREAM_FILES:
        snap = os.path.join(SNAPSHOT_DIR, entry["snapshot"])
        ours = os.path.join(ROOT, entry["ours"])
        item = {
            "upstream": entry["upstream"],
            "ours": entry["ours"],
            "snapshot_present": os.path.exists(snap),
            "ours_present": os.path.exists(ours),
        }
        if item["snapshot_present"] and item["ours_present"]:
            try:
                proc = subprocess.run(
                    ["diff", "-u", snap, ours],
                    capture_output=True, text=True, timeout=30,
                )
                added = sum(1 for ln in proc.stdout.splitlines()
                            if ln.startswith("+") and not ln.startswith("+++"))
                removed = sum(1 for ln in proc.stdout.splitlines()
                              if ln.startswith("-") and not ln.startswith("---"))
                item["diff_added"] = added
                item["diff_removed"] = removed
            except (OSError, subprocess.TimeoutExpired):
                item["diff_error"] = True
        results.append(item)
    return results


# -------------------------------------------------------------------- main

def check_koreader(rows):
    """Compare our KOReader pin against upstream. Returns (status, detail)."""
    row = next((r for r in rows if r.get("线名") == "koreader"), None)
    if not row:
        return "skip", "koreader not in registry"

    pinned = row.get("基线标识", "")
    latest = upstream_latest_release("koreader/koreader")
    if latest == "no-cli":
        return "no-cli", ("the gh CLI was not found -- install it, or put it on "
                          "PATH, to check upstream releases")
    if latest == "unreachable":
        return "unknown", "could not reach GitHub for the latest release"
    if latest == "no-releases":
        return "unknown", "GitHub reports no stable release for koreader/koreader"

    latest_tag, published = latest
    if latest_tag == pinned:
        return "ok", (f"pinned {pinned} == upstream latest release {latest_tag} "
                      f"(published {published})")

    # A newer tag may exist without a release (KOReader tags before building).
    # Report it, but do not call it "behind" until there is an actual release.
    tags = upstream_tags("koreader/koreader")
    extra_tags = [t for t in tags if t not in (pinned, latest_tag)]
    note = f"  [tags without a release: {', '.join(extra_tags)}]" if extra_tags else ""
    return "behind", (f"pinned {pinned} but upstream latest release is {latest_tag} "
                      f"(published {published}){note}")


def check_weread(rows):
    """Check both WeRead lines: the upstream we pin, and our fork."""
    out = []
    for name in ("weread-upstream", "weread-fork"):
        row = next((r for r in rows if r.get("线名") == name), None)
        if not row:
            continue
        # A planned line records a decision, not a pin to verify.
        if row.get("状态") == "planned":
            continue
        repo = row.get("上游仓库", "")
        pinned = row.get("基线标识", "")
        latest = upstream_latest_release(repo)
        if latest == "no-cli":
            out.append((name, "no-cli",
                        f"{repo}: the gh CLI was not found -- install it, or "
                        f"put it on PATH, to check upstream releases"))
            continue
        if latest == "unreachable":
            out.append((name, "unknown", f"{repo}: could not reach GitHub"))
            continue
        if latest == "no-releases":
            # A GitHub fork carries no release assets of its own -- that is
            # expected, not a fault.  It means this line can only be pinned by
            # a commit, and its OTA has to be repointed at a release we make.
            out.append((name, "no-release",
                        f"{repo}: has no release of its own (a fork carries none) -- "
                        f"pinned by commit {row.get('基线commit', '?')[:12]}"))
            continue
        latest_tag, published = latest
        if latest_tag == pinned:
            out.append((name, "ok", f"pinned {pinned} == latest release {latest_tag}"))
            continue
        detail = (f"pinned {pinned}, upstream latest release is {latest_tag} "
                  f"(published {published})")
        asset = row.get("制品", "-")
        if asset and asset != "-":
            digest = asset_digest(repo, pinned, asset)
            if digest:
                detail += f"; the pinned asset's sha256 is still {digest[:16]}..."
                if digest == row.get("制品SHA256"):
                    detail += " (matches our pin)"
                else:
                    detail += " (DOES NOT match our pin)"
        out.append((name, "behind", detail))

    # The thing that actually bites: the plugin updates itself, and its
    # self-update target is a moving `releases/latest`, not our pin.
    # Iterate over a copy -- we are about to append to the list.
    for name, status, detail in list(out):
        if name == "weread-upstream":
            out.append((
                name + ":ota",
                "warn",
                "the plugin's built-in OTA fetches `<upstream>/releases/latest`, "
                "not our pinned version -- our pin does NOT stop a self-update",
            ))
    return out


def repo_file_md5(name):
    """md5 of a file in this repo's build/r7s/ directory (the files we install)."""
    path = os.path.join(ROOT, "build", "r7s", name)
    if not os.path.isfile(path):
        return ""
    with open(path, "rb") as fh:
        return hashlib.md5(fh.read()).hexdigest()


def repo_wrapper_md5():
    """md5 of the boot wrapper in this repo (the file we install)."""
    return repo_file_md5("startqpe-wrapper.sh")


def check_boot_wrapper(dev_wrapper, report, dev_user_wrapper=""):
    """Compare the device's boot files with this repo's sources.

    Since 2026-12-08 the device has **two** boot files (two-stage install):

      /opt/script/startqpe  = the shim    (build/r7s/startqpe-shim.sh)
      /user/r7s_startqpe.sh = the wrapper (build/r7s/startqpe-wrapper.sh)

    ``dev_wrapper`` is the md5 of /opt/script/startqpe; ``dev_user_wrapper``
    is the md5 of /user/r7s_startqpe.sh (empty when that file is not there).

    The wrapper is the file that decides **which login program** the backdoor
    telnetd gets, so a device running an older wrapper does not merely "miss a
    feature" -- it silently ignores `/user/r7s_backdoor.pass` and keeps handing
    out a passwordless root shell.  (Measured 2026-12-06: the device ran the
    wrapper from 2026-10-26, two commits before the password switch existed.)

    Returns True when a gap was found.
    """
    dev_opt = (dev_wrapper or "").strip()
    dev_user = (dev_user_wrapper or "").strip()
    want_shim = repo_file_md5("startqpe-shim.sh")
    want_wrapper = repo_wrapper_md5()

    # Nothing to compare against: the device is offline or the file is gone.
    # "could not determine" is not "drifted".
    if not dev_opt and not dev_user:
        return False
    if not want_wrapper:
        return False

    # Layout A -- two-stage: shim in /opt, wrapper in /user.
    if want_shim and dev_opt == want_shim:
        if dev_user == want_wrapper:
            report["lines"].append({
                "line": "device:boot-wrapper", "status": "ok",
                "detail": (f"device boot files = repo sources "
                           f"(shim {dev_opt[:12]}, wrapper {dev_user[:12]})"),
            })
            return False
        report["lines"].append({
            "line": "device:boot-wrapper", "status": "gap",
            "detail": (f"the shim is installed but /user/r7s_startqpe.sh is "
                       f"{dev_user[:12] or 'missing'} while the repo source is "
                       f"{want_wrapper[:12]} -- the shim would fall into RESCUE "
                       f"mode, so the device boots without KOReader"),
        })
        return True

    # Layout B -- the wrapper itself sits in /opt (older install): still fine,
    # it just has no shim in front of it.
    if dev_opt == want_wrapper:
        report["lines"].append({
            "line": "device:boot-wrapper", "status": "ok",
            "detail": (f"device /opt/script/startqpe = repo wrapper "
                       f"({dev_opt[:12]}) -- direct layout, no shim"),
        })
        return False

    report["lines"].append({
        "line": "device:boot-wrapper", "status": "gap",
        "detail": (f"device /opt/script/startqpe is {dev_opt[:12]}, "
                   f"repo sources are shim {want_shim[:12]} / wrapper "
                   f"{want_wrapper[:12]} -- the device does not have this "
                   f"repo's backdoor switches"),
    })
    return True


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--device", action="store_true",
                    help="also read the device and compare against the pins (read-only)")
    ap.add_argument("--koreader", action="store_true", help="only the KOReader line")
    ap.add_argument("--weread", action="store_true", help="only the WeRead lines")
    ap.add_argument("--json", action="store_true", help="machine readable output")
    args = ap.parse_args()

    rows = read_registry()
    if rows is None:
        print(f"registry not found: {BASELINES}", file=sys.stderr)
        return 2

    # Default: both lines.  --koreader / --weread narrow it to one.
    want_ko = args.koreader or not args.weread
    want_wr = args.weread or not args.koreader

    report = {"registry": os.path.relpath(BASELINES, ROOT), "lines": []}
    worst = "ok"

    if want_ko:
        status, detail = check_koreader(rows)
        report["lines"].append({"line": "koreader", "status": status, "detail": detail})
        if status in ("behind", "gap"):
            worst = "drift"
        elif status == "unknown" and worst == "ok":
            worst = "unknown"

    if want_wr:
        for name, status, detail in check_weread(rows):
            report["lines"].append({"line": name, "status": status, "detail": detail})
            if status == "behind":
                worst = "drift"
            elif status == "warn" and worst == "ok":
                worst = "warn"
            elif status == "no-release" and worst == "ok":
                # Not a fault: a fork has no release of its own.  Informational.
                worst = "info"
            elif status == "unknown" and worst == "ok":
                worst = "unknown"

    report["overlays"] = overlay_status()
    report["device"] = {}

    # The scripts carry a second copy of the pins; a mismatch there is the
    # most likely way for the registry and reality to diverge.
    issues = constants_vs_registry(rows)
    report["constant_issues"] = issues
    for issue in issues:
        report["lines"].append({
            "line": "scripts", "status": "gap", "detail": issue,
        })
        worst = "drift"

    # The device-shell rules (ASCII-only output, no `dirname --`).
    device_issues, device_known = device_side_rules()
    report["device_side_issues"] = device_issues
    report["device_side_known"] = device_known
    for issue in device_issues:
        report["lines"].append({
            "line": "device-side", "status": "gap", "detail": issue,
        })
        worst = "drift"
    for issue in device_known:
        report["lines"].append({
            "line": "device-side:known", "status": "known", "detail": issue,
        })

    if args.device:
        dev = device_version_probe()
        report["device"] = dev
        ko_row = next((r for r in rows if r.get("线名") == "koreader"), None)
        wr_row = next((r for r in rows if r.get("线名") == "weread-upstream"), None)
        wr_fork_row = next((r for r in rows if r.get("线名") == "weread-fork"), None)

        dev_ko = dev.get("koreader", "")
        dev_plugin = dev.get("plugin_version", "")

        if ko_row:
            want_ko_ver = ko_row.get("基线标识", "")
            # The device reports the tag as-is ("v2026.07.1"), the registry
            # may or may not carry the "v" prefix, and the plugin's _meta.lua
            # reports a bare version ("1.6.0").  Compare normalised forms.
            if dev_ko and registry_version(dev_ko) != registry_version(want_ko_ver):
                report["lines"].append({
                    "line": "device:koreader", "status": "gap",
                    "detail": f"device runs {dev_ko}, registry pins {want_ko_ver}",
                })
                worst = "drift"
            elif dev_ko:
                report["lines"].append({
                    "line": "device:koreader", "status": "ok",
                    "detail": f"device runs {dev_ko} = pinned",
                })

        if wr_row and dev_plugin:
            want_plugin = wr_row.get("基线标识", "")
            if registry_version(dev_plugin) != registry_version(want_plugin):
                fork_ver = (wr_fork_row or {}).get("基线标识", "?")
                report["lines"].append({
                    "line": "device:weread", "status": "gap",
                    "detail": (f"device runs plugin {dev_plugin}; registry pins "
                               f"{want_plugin} (fork target {fork_ver})"),
                })
                worst = "drift"
            else:
                report["lines"].append({
                    "line": "device:weread", "status": "ok",
                    "detail": f"device runs plugin {dev_plugin} = pinned",
                })
        elif not dev_plugin:
            report["lines"].append({
                "line": "device:weread", "status": "gap",
                "detail": "plugin version could not be read from the device",
            })

        # The boot files on the device vs the ones in this repo.
        if check_boot_wrapper(dev.get("wrapper_md5"), report,
                              dev.get("user_wrapper_md5")):
            worst = "drift"

    report["worst"] = worst

    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print("=== 基线漂移检查 ===")
        print(f"registry: {report['registry']}")
        print()
        for item in report["lines"]:
            mark = {"ok": "OK  ", "behind": "BEHIND", "gap": "GAP ",
                    "warn": "WARN", "skip": "--  ", "unknown": "?   ",
                    "known": "KNOWN",
                    "no-release": "INFO"}.get(item["status"], "????")
            print(f"[{mark}] {item['line']}: {item['detail']}")
        print()
        print("=== 覆盖上游的文件（相对归档快照的差异） ===")
        for item in report["overlays"]:
            if item.get("snapshot_present") and item.get("ours_present"):
                print(f"  {item['upstream']}: +{item['diff_added']} / -{item['diff_removed']} "
                      f"(ours: {item['ours']})")
            else:
                print(f"  {item['upstream']}: snapshot or overlay missing")
        if report["device"]:
            print()
            print("=== 设备实测 ===")
            print(f"  {json.dumps(report['device'], ensure_ascii=False)}")
        if report["constant_issues"]:
            print()
            print("=== 脚本常量 vs 登记表 ===")
            for issue in report["constant_issues"]:
                print(f"  ! {issue}")

    if worst == "drift":
        return 1
    if worst == "unknown":
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
