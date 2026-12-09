#!/usr/bin/env python3
"""Check that the GitHub Pages site can actually be built.

    python3 tools/r7s_pages_check.py

Why this exists
---------------
The Pages site is built by Jekyll **on GitHub's runners**, not by us.  So a
broken ``_config.yml`` or a page without front matter is not noticed until
the deploy job fails -- and by then the site is either stale or gone.

This script checks the things that are checkable without Ruby:

  * the four files the build needs are there;
  * the page has YAML front matter (otherwise Jekyll renders it as plain
    text and the whole layout is lost);
  * every link in the page is absolute (a relative link inside a Jekyll
    site points at the *site*, not at the repository -- so it would 404);
  * the workflow asks for the permissions Pages needs
    (``pages: write`` and ``id-token: write``) -- without them the deploy
    step fails with a confusing "403" instead of a clear one.

Deliberately NOT checked: that Jekyll really builds.  That needs Ruby and a
network; the CI's own ``pages.yml`` job is the real check.  What this
catches is the class of mistakes that would otherwise only show up on the
deploy.
"""

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Where the site lives **in the published repo** (the source repo keeps it
# under build/r7s/public/).
CANDIDATE_ROOTS = [ROOT, os.path.join(ROOT, "build", "r7s", "public")]

NEEDED = [
    "_config.yml",
    "Gemfile",
    "site/index.md",
    ".github/workflows/pages.yml",
]


def site_root():
    """The directory the site is built from (published layout first)."""
    for base in CANDIDATE_ROOTS:
        if os.path.isfile(os.path.join(base, "site", "index.md")):
            return base
    return None


def main():
    problems = []
    base = site_root()
    if base is None:
        print("FAIL: site/index.md not found in either layout")
        return 1

    for rel in NEEDED:
        if not os.path.isfile(os.path.join(base, rel)):
            problems.append(f"missing: {rel}")

    page_path = os.path.join(base, "site", "index.md")
    if os.path.isfile(page_path):
        with open(page_path, encoding="utf-8") as fh:
            page = fh.read()
        # front matter: the file must start with "---" and have a closing one
        if not page.startswith("---\n"):
            problems.append("site/index.md: no YAML front matter "
                            "(Jekyll would render it as plain text)")
        elif not re.match(r"^---\n.*?\n---\n", page, re.S):
            problems.append("site/index.md: the front matter is not closed")
        # links: inside a Jekyll site a relative link points at the site
        for link in re.findall(r"\]\(([^)]+)\)", page):
            if link.startswith(("http://", "https://", "#", "mailto:")):
                continue
            problems.append(
                f"site/index.md: relative link {link!r} -- inside the site it "
                "points at the site, not at the repository")

    cfg_path = os.path.join(base, "_config.yml")
    if os.path.isfile(cfg_path):
        with open(cfg_path, encoding="utf-8") as fh:
            cfg = fh.read()
        if "include:" not in cfg or "site" not in cfg:
            problems.append("_config.yml: the 'include' list must contain "
                            "'site', otherwise Jekyll compiles the whole "
                            "repository (100+ md) and their relative links "
                            "break")
        for key in ("title:", "theme:"):
            if key not in cfg:
                problems.append(f"_config.yml: missing {key}")

    wf_path = os.path.join(base, ".github", "workflows", "pages.yml")
    if os.path.isfile(wf_path):
        with open(wf_path, encoding="utf-8") as fh:
            wf = fh.read()
        for need in ("pages: write", "id-token: write"):
            if need not in wf:
                problems.append(
                    f".github/workflows/pages.yml: missing permission "
                    f"'{need}' -- the deploy step would fail with a 403")
        for need in ("actions/deploy-pages", "actions/upload-pages-artifact"):
            if need not in wf:
                problems.append(
                    f".github/workflows/pages.yml: missing {need}")

    if problems:
        print(f"=== Pages 检查未通过（{len(problems)} 条）===")
        for p in problems:
            print(f"  ✗ {p}")
        return 1
    print("=== Pages 检查通过：四件套齐全、front matter 有效、链接全是绝对 URL ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())
