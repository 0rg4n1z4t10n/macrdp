#!/bin/bash
# CI, on Linux: what can be said about the sources without Apple's SDK.
#
#   tools/ci/lint.sh
set -uo pipefail
cd "$(dirname "$0")/../.."
rc=0
tools/ci/workflows.py || rc=1
tools/ci/plan.py test || rc=1
git ls-files -z '*.sh' | xargs -0 shellcheck -S error || rc=1
git ls-files -z '*.py' | xargs -0 python3 -c 'import ast, sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]' || rc=1
git ls-files -z '*.swift' | xargs -0 -n 1 swiftc -frontend -parse || rc=1
[ $rc = 0 ] && echo "lint: all good"
exit $rc
