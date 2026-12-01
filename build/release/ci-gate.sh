#!/bin/sh
# Waits for the CI run of the commit a release tag points to: the push of that commit to main, in ci.yml, must end in success. The
# release workflow runs this in a job of its own while the builds run, and signing and publishing need it. Nothing here is
# written: the answer comes from the Actions API with a read-only token.
#   ci-gate.sh --commit SHA
# Environment: GH_TOKEN and GH_REPO (or GITHUB_REPOSITORY); CI_WAIT (seconds to wait for the run to appear and to end, default
# 1800, 0 looks once) and CI_POLL (seconds between looks, default 30). A tag can be pushed seconds after its commit, so a run
# that does not exist yet is a reason to wait, not to fail.
# Exit codes: see lib.sh. 0: the run succeeded; 3: it ended otherwise (failure, cancelled, skipped); 2: there is still no
# run when the time is up; 5: it is still running when the time is up, or GitHub gave no readable answer.
set -eu
BUILD=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=/dev/null
. "$BUILD/release/lib.sh"

COMMIT=""
while [ $# -gt 0 ]; do
    case $1 in
        --commit) COMMIT=${2:?--commit needs a commit}; shift 2 ;;
        *) die 1 "usage: $PROG --commit SHA" ;;
    esac
done
[ -n "$COMMIT" ] || die 1 "usage: $PROG --commit SHA"
is_hex "$COMMIT" 40 || die 2 "$COMMIT is not a commit"
release_init
limit=${CI_WAIT:-1800}
poll=${CI_POLL:-30}
case $limit$poll in *[!0-9]*) die 1 "CI_WAIT and CI_POLL are whole seconds" ;; esac
[ "$poll" -gt 0 ] || die 1 "CI_POLL must be at least 1"
TAB=$(printf '\t')

waited=0
while :; do
    id="" status=""
    row=$(gh_ci_run "$COMMIT") || die 5 "cannot read the runs of ci.yml in $GH_REPO"
    if [ -z "$row" ]; then
        state=none
    else
        printf '%s\n' "$row" | grep -Eq "^[0-9]+${TAB}[a-z_]+${TAB}[a-z_-]+\$" || die 5 "the answer for the CI run of $COMMIT is not readable: $row"
        id=$(printf '%s\n' "$row" | cut -f1)
        status=$(printf '%s\n' "$row" | cut -f2)
        conclusion=$(printf '%s\n' "$row" | cut -f3)
        if [ "$status" != completed ]; then
            state=running
        elif [ "$conclusion" = success ]; then
            echo "CI run $id of $COMMIT succeeded"
            exit 0
        else
            die 3 "CI run $id of $COMMIT ended with $conclusion: fix it and push, then move the tag or release a higher version (docs/release.md, Partial failures), or re-run this job if CI was re-run and is green"
        fi
    fi
    if [ "$waited" -ge "$limit" ]; then
        case $state in
            none) die 2 "no CI run of ci.yml for the push of $COMMIT to main after ${limit}s: was the commit pushed to main?" ;;
            *) die 5 "the CI run $id of $COMMIT is still $status after ${limit}s: re-run this job when it has ended" ;;
        esac
    fi
    echo "CI of $COMMIT: ${state}${status:+ ($status)}, waited ${waited}s"
    sleep "$poll"
    waited=$((waited + poll))
done
