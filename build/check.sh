#!/bin/sh
# The checks to run before a commit, in one place. .github/workflows/ci.yml runs them as separate jobs, with a few more: keep the two in step.
# Stops at the first failure and ends with what ran and what was skipped (a missing tool skips its step).
#   build/check.sh
# simulate.sh and repo-test.sh need ostree and are not run here: docs/release.md (Testing the pipeline locally) says how to run them in a container.
set -eu

cd "$(dirname "$0")/.."

ran=
skipped=
current=
tmphome=

finish() {
    status=$?
    trap - EXIT
    [ -z "$tmphome" ] || rm -rf "$tmphome"
    echo
    [ "$status" -eq 0 ] || echo "FAILED: ${current:-start}"
    echo "ran:${ran:- none}"
    echo "skipped:${skipped:- none}"
    exit "$status"
}
trap finish EXIT

step() {
    current=$1
    echo "== $1"
}

done_step() {
    ran="$ran
  $current"
    current=
}

skip() {
    echo "== $1: skipped, $2"
    skipped="$skipped
  $1 ($2)"
}

step "docs links"
python3 build/ci/docs-links-test.py
done_step

step "clippy"
cargo clippy --locked --all-targets --all-features -- -D warnings
done_step

step "tests with an empty home folder"
tmphome=$(mktemp -d)
env CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" HOME="$tmphome" cargo test --locked --all-features
done_step

step "packaging tests"
for t in build/ci/changes-test.sh build/release/tarball-test.sh build/clean-dist-test.sh build/release/version-bump-test.sh build/release/check-env-test.sh build/smoke-test-test.sh build/release/pins-test.sh; do
    code=0
    sh "$t" || code=$?
    case $code in
        0) ;;
        77) skip "${t##*/}" "a tool it needs is not installed" ;;
        *) exit "$code" ;;
    esac
done
code=0
sh build/dev-run-test.sh || code=$?
case $code in
    0) ;;
    77) skip "dev-run-test.sh" "bwrap is missing or cannot create a user namespace" ;;
    *) exit "$code" ;;
esac
done_step

if command -v shellcheck >/dev/null 2>&1; then
    step "shellcheck"
    shellcheck -s sh -S warning build/*.sh build/*/*.sh build/release/testdata/*
    done_step
else
    skip "shellcheck" "not installed"
fi

if command -v desktop-file-validate >/dev/null 2>&1 && command -v appstreamcli >/dev/null 2>&1 && command -v xmllint >/dev/null 2>&1; then
    step "desktop, metainfo and MIME files"
    desktop-file-validate data/io.github.the_beper.PaletoModkit.desktop
    appstreamcli validate --no-net data/io.github.the_beper.PaletoModkit.metainfo.xml
    xmllint --noout data/io.github.the_beper.PaletoModkit.mime.xml
    done_step
else
    skip "desktop, metainfo and MIME files" "desktop-file-validate, appstreamcli or xmllint not installed"
fi

if command -v cargo-deny >/dev/null 2>&1; then
    step "cargo deny"
    cargo deny check
    done_step
else
    skip "cargo deny" "not installed"
fi
