#!/usr/bin/env python3
"""tools/lint-tests.py [REPO] - tests that would pass while a module dies halfway.

A test runs a module through a helper, run_x() ( set -Eeuo pipefail; ...; module_x ). Called as
`run_x ... || ...`, `run_x ... && ...` or `if run_x ...`, bash ignores errexit in it, even though the
helper turns it on: a command failing in the middle of the module goes unnoticed and the test passes.
Run it on its own line instead:  set +e; run_x ...; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "..."
Exit 1 and the places, when there are any. Part of tests/run_all.sh (lint).
"""
import glob
import os
import re
import sys

repo = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
found = []
for f in sorted(glob.glob(os.path.join(repo, "tests", "*.sh"))):
    text = open(f, encoding="utf-8").read()
    runners = set(re.findall(r"^(run_[a-z0-9_]+)\s*\(\)", text, re.M))
    for n, line in enumerate(text.splitlines(), 1):
        plain = re.sub(r"\d?>&\d|&>", " ", line)          # redirections are not && / ||
        for r in runners:
            if re.search(r"(^|[;(]\s*|&&\s*|\|\|\s*|!\s+)" + r + r"\b[^;|&]*(\|\||&&)", plain) \
                    or re.search(r"\b(if|while|until)\s+!?\s*" + r + r"\b", plain):
                found.append(f"{os.path.relpath(f, repo)}:{n}: {r} in a && / || / if (errexit is off in it)")
for x in found:
    print("    " + x)
sys.exit(1 if found else 0)
