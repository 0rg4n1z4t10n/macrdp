#!/usr/bin/env python3
"""CI: which Macs a run needs, and for which parts of the tests (docs/ci.md).

  tools/ci/plan.py        writes os, parts and release to $GITHUB_OUTPUT
  tools/ci/plan.py test   checks the table below
"""
import fnmatch
import json
import os
import subprocess
import sys

ALL = "rdp viewer mcp apps modes ask package"
RELEASE_MACS = ["macos-15", "macos-26"]

# The first pattern that fits a changed file says what to test.
TABLE = [
    ("server/modes.*", "modes ask"),
    ("server/guide.*", "modes"),
    ("server/remoteapps.*", "apps modes"),
    ("server/windowstream.*", "apps modes"),
    ("server/appaudio.*", "apps"),
    ("server/direct.*", "apps"),
    ("server/slider.*", "apps"),
    ("server/ask*", "ask"),
    ("server/agent.*", "mcp apps modes"),
    ("server/viewer*", "viewer mcp apps modes ask"),
    ("server/latencyclock.*", "viewer"),
    ("server/peer.*", "rdp modes"),
    ("server/rfx.*", "rdp"),
    ("server/planar.*", "rdp"),
    ("server/avc444.*", "rdp"),
    ("server/h264join.*", "rdp"),
    ("server/clipboard.*", "rdp modes"),
    ("server/audio.*", "rdp"),
    ("server/*", "rdp viewer mcp apps modes"),
    ("transport/*", "viewer mcp apps modes"),
    ("viewer/Core/Ask.swift", "ask package"),
    ("viewer/Core/*", "viewer mcp apps modes ask package"),
    ("viewer/AppsBench/*", "apps"),
    ("viewer/ModesBench/*", "modes"),
    ("viewer/*Bench/*", "viewer"),
    ("viewer/*", "apps modes package"),
    ("mcp/*", "mcp package"),
    ("tools/build-mcp.sh", "mcp package"),
    ("tools/mcp*", "mcp"),
    ("tools/build-viewer.sh", "viewer apps modes package"),
    ("tools/make-dmg.sh", "package"),
    ("tools/remoteapps/*", "apps modes"),
    ("tools/modes/*", "modes"),
    ("tools/capturebench.m", "rdp viewer"),
    ("tools/latency_shm.h", "rdp viewer"),
    ("tools/rdptest.c", "rdp"),
    ("tools/compare_frames.py", "rdp"),
    ("tools/*probe.m", "rdp"),
    ("tools/*bench.m", "rdp"),
    ("Sources/*", "rdp"),
    ("Package.swift", "rdp"),
    ("tools/h264join_test.*", ""),
    ("tools/ci/*", ""),
    ("tools/transport/*", ""),
    ("tools/background/*", ""),
    ("tools/gestures/*", ""),
    ("tools/research/*", ""),
    ("tools/__pycache__/*", ""),
    (".github/*", ""),
    ("docs/*", ""),
    ("README.md", ""),
    ("LICENSE", ""),
    ("VERSION", ""),
    (".gitignore", ""),
    ("*", ALL),
]


def parts_of(files):
    parts = set()
    for f in files:
        parts |= set(next(p for pattern, p in TABLE if fnmatch.fnmatchcase(f, pattern)).split())
    return " ".join(p for p in ALL.split() if p in parts)


def run(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True).stdout


def plan(event, ref, macs, parts):
    if ref == "refs/heads/master":
        version = open("VERSION").read().strip()
        released = run("gh", "release", "list", "--limit", "1000", "--json", "tagName", "--jq", ".[].tagName").split()
        if f"v{version}" not in released:
            if f"What's new in {version}:" not in open("docs/release-notes.md").read():
                sys.exit(f"::error::docs/release-notes.md says nothing about {version}")
            return RELEASE_MACS, ALL, True
    if event != "workflow_dispatch":
        return [], "", False
    if parts in ("", "changed"):
        parts = parts_of(run("git", "diff", "--name-only", "origin/master...HEAD").split("\n")[:-1])
    elif parts == "all":
        parts = ALL
    unknown = set(parts.split()) - set(ALL.split())
    if unknown:
        sys.exit(f"::error::no such part: {' '.join(sorted(unknown))} (there are: {ALL})")
    return (json.loads(macs) if parts else []), parts, False


def test():
    for files, want in [
        (["docs/ci.md", ".github/workflows/ci.yml", "VERSION"], ""),
        (["server/remoteapps.m"], "apps modes"),
        (["server/rfx.m", "server/agent.m"], "rdp mcp apps modes"),
        (["server/capture.m"], "rdp viewer mcp apps modes"),
        (["viewer/App/Model.swift"], "apps modes package"),
        (["viewer/GestureBench/main.swift"], "viewer"),
        (["CMakeLists.txt"], ALL),
        (["something/new.c"], ALL),
        ([], ""),
    ]:
        got = parts_of(files)
        if got != want:
            sys.exit(f"FAIL  {files}: {got!r}, not {want!r}")
    print("plan: all good")


if sys.argv[1:] == ["test"]:
    test()
else:
    macs, parts, release = plan(os.environ["GITHUB_EVENT_NAME"], os.environ["GITHUB_REF"],
                                os.environ.get("MACS") or '["macos-15"]', os.environ.get("PARTS", ""))
    lines = f"os={json.dumps(macs)}\nparts={parts}\nrelease={json.dumps(release)}\n"
    print(lines, end="")
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        out.write(lines)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
        out.write(f"Macs: {', '.join(macs) or 'none'}. Parts: {parts or 'none'}." + (" This is a release." if release else "") + "\n")
