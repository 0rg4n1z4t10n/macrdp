#!/bin/bash
# CI: succeeds if GitHub never found a Mac for some of a run's build jobs and
# nothing else went wrong in the others.
#
#   tools/ci/dropped.sh RUN ATTEMPT
set -euo pipefail
api=repos/${GITHUB_REPOSITORY:?}/actions/runs/${1:?run}/attempts/${2:?attempt}/jobs
jobs=$(gh api "$api?per_page=100" --jq '.jobs[] | select(.name | startswith("build")) | select(.status == "completed" and .conclusion != "success") | .id')
[ -n "$jobs" ] || { echo "every Mac job passed"; exit 1; }
for id in $jobs; do
	notes=$(gh api "repos/$GITHUB_REPOSITORY/check-runs/$id/annotations" --jq '.[].message')
	case $notes in
		*"was not acquired by Runner"*) echo "job $id got no Mac" ;;
		*) echo "job $id did not pass for another reason"; exit 1 ;;
	esac
done
