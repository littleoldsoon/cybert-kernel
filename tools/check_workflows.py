#!/usr/bin/env python3
"""Lint the repo's GitHub workflows before they ever reach CI.

Catches the two mistakes that actually cost us runs:
  1. invalid YAML;
  2. a `run:` block that bash cannot parse -- e.g. a lost line-continuation
     backslash inside a `for ... in` list, which GitHub accepts as YAML and
     then fails 3 minutes into the job with "syntax error near unexpected token".

Usage: python3 tools/check_workflows.py [workflows_dir]
Exit:  0 = clean, 1 = problems found.
"""
import os
import subprocess
import sys
import tempfile

import yaml


def iter_run_blocks(node, path):
    if isinstance(node, dict):
        for key, value in node.items():
            yield from iter_run_blocks(value, f"{path}.{key}")
    elif isinstance(node, list):
        for i, value in enumerate(node):
            yield from iter_run_blocks(value, f"{path}[{i}]")
    elif isinstance(node, str) and path.endswith(".run"):
        yield path, node


def main(argv):
    root = argv[1] if len(argv) > 1 else os.path.join(".github", "workflows")
    failures = 0
    for name in sorted(os.listdir(root)):
        if not name.endswith((".yml", ".yaml")):
            continue
        full = os.path.join(root, name)
        try:
            doc = yaml.safe_load(open(full, encoding="utf-8"))
        except yaml.YAMLError as exc:
            print(f"FAIL {name}: invalid YAML: {exc}")
            failures += 1
            continue
        checked = 0
        for where, script in iter_run_blocks(doc, name):
            handle = tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False, encoding="utf-8")
            handle.write(script)
            handle.close()
            proc = subprocess.run(["bash", "-n", handle.name], capture_output=True, text=True)
            os.unlink(handle.name)
            checked += 1
            if proc.returncode != 0:
                print(f"FAIL {where}: bash syntax error: {proc.stderr.strip()}")
                failures += 1
        print(f"OK   {name}: {checked} run block(s)")
    print("clean" if failures == 0 else f"{failures} problem(s)")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
