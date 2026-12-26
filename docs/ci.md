# What CI runs, and when

GitHub runs only a few Macs at a time for the whole organization, and they are
what everything waits for. So Linux checks every push, and a Mac runs only
before a release or when somebody asks for one.

| | Linux | Macs |
| --- | --- | --- |
| Push to a branch, pull request | checks | none |
| Push to master, `VERSION` already released | checks | none |
| Push to master with a new `VERSION` | checks, publishing | macOS 15 and 26, every part |
| **CI** started by hand | checks | those asked for (macOS 15), the parts that the branch changed |

Macs start only once the checks have passed. A newer run started by hand
replaces the older one of its branch. Runs on master are never cancelled.

When no Mac is free for a while (15 minutes to an hour so far), GitHub drops the
job that waits. CI then starts that job again by itself, up to nine times, and
keeps the result of the Macs that did run. Any other failure stays a failure.

## The checks (Linux)

`.github/workflows/checks.yml`:

- `tools/ci/lint.sh`: the workflows keep to the rules below, scripts, and the
  syntax of Swift files. Types can't be checked without Apple's SDK.
- `tools/h264join_test.sh`: joining two H.264 streams into one for AVC444.
- `tools/transport/ci.sh`: macrdp's transport on a made-up clock, also with the
  address and undefined behaviour sanitizers, then real sockets through a
  network that loses and delays packets. On x86-64 and ARM, as the error
  correction has code of its own for each.

## The parts (Macs)

| Part | What it tests |
| --- | --- |
| `rdp` | Capture and encoder probes; FreeRDP's client for H.264, AVC444, RemoteFX as Windows App on iPhone, UDP, settings, resizing, clipboard, sound and NLA |
| `viewer` | macrdp Viewer's benchmark: codecs, pointer, a wrong password, the latency clock |
| `mcp` | macrdp-mcp, end to end |
| `apps` | An app's windows, each on its own |
| `modes` | Watching, pointing things out and controlling, by macrdp Viewer and an RDP client; with `package` in a run started by hand, macrdp Viewer's own window too |
| `package` | The installers, macrdp Viewer for iPhone and iPad among them; the app without Homebrew, and opened from Finder |

macrdp itself is built for every part. `tools/ci/plan.py` has the table of
which files need which parts; a file it doesn't know needs all of them.

## Trying a branch on a Mac

```
gh workflow run ci.yml --ref BRANCH
gh workflow run ci.yml --ref BRANCH -f parts="apps mcp"
gh workflow run ci.yml --ref BRANCH -f os='["macos-26"]' -f parts=all
```

One macOS version is enough while working: the release tests the others. Ask
for another one only for what differs there. `-f parts=package` makes
installers to try, as the run's artifact `macrdp-dmg`.

macOS 27 (`xcode-27`) is not part of a release's tests. Run it once by hand when
a change leans on how macOS itself behaves.

Remote apps, Transport, Gestures, Input to one app and Research go deeper than
CI does. They only run by hand, on one Mac unless told otherwise.

## Adding a test

1. Write it as a script in `tools/`, as `tools/remoteapps/ci.sh` is.
2. If it needs neither a screen nor Apple's frameworks, call it from
   `checks.yml`.
3. Otherwise make it a step of the job `build` in `ci.yml`, with an `if` for
   its part, and give its files a line in `tools/ci/plan.py`. A new part goes
   into `ALL` there.

A workflow of its own is only for what a release doesn't need. If it uses a Mac,
it is started by hand only, has the job `checks` that its other jobs need, and
a `concurrency` group for its branch. The checks fail otherwise:

```yaml
on:
  workflow_dispatch:
    inputs:
      os:
        default: '["macos-15"]'

concurrency:
  group: NAME-${{ github.ref }}
  cancel-in-progress: true

jobs:
  checks:
    uses: ./.github/workflows/checks.yml
  NAME:
    needs: checks
    strategy:
      matrix:
        os: ${{ fromJSON(inputs.os) }}
    runs-on: ${{ matrix.os }}
```

## Releases

A new `VERSION` on master, with its notes in `docs/release-notes.md`, is a
release. Both Macs test everything, the one with macOS 15 also makes the
installers, and once both have passed a Linux job publishes them. Until then,
push to master only with `[skip ci]`: another push would start its own two Macs
for the same version.
