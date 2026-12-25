#!/usr/bin/env python3
"""CI: GitHub's Macs are scarce, so no workflow may start one without need (docs/ci.md)."""
import glob
import sys

import yaml

bad = []
for path in sorted(glob.glob(".github/workflows/*.yml")):
    flow = yaml.safe_load(open(path))
    on = flow[True]
    triggers = {on} if isinstance(on, str) else set(on)
    for name, job in flow["jobs"].items():
        if "uses" in job:
            continue
        machines = job["runs-on"]
        if machines == "${{ matrix.os }}":
            machines = job["strategy"]["matrix"]["os"]
        if all(m.startswith("ubuntu") for m in ([machines] if isinstance(machines, str) else machines)):
            continue
        needs = job.get("needs", [])
        if path != ".github/workflows/ci.yml" and triggers - {"workflow_dispatch"}:
            bad.append(f"{path}: {name} may use a Mac, so the workflow may only be started by hand")
        if "checks" not in ([needs] if isinstance(needs, str) else needs):
            bad.append(f"{path}: {name} may use a Mac, so it needs the job checks (checks.yml) first")
        if "concurrency" not in flow:
            bad.append(f"{path}: a new run should cancel the older one of its branch (concurrency)")
for line in bad:
    print(f"::error::{line}")
if not bad:
    print("workflows: all good")
sys.exit(bool(bad))
